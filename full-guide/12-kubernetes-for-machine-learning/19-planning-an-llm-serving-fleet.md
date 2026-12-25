# 19: Planning an LLM serving fleet: capacity, cost, start-up, engines and disaggregation

> Plan a serving fleet from a knee, an SLO and a forecast to replicas, GPUs,
> nodes, regions and a bill, and read the start-up, engine and prefill/decode
> choices that move those numbers. The lab runs a simulated fleet on kind, a
> capacity script with tests, and a prefill/decode latency model.

**Estimated time:** ~70 min read · ~15 min hands-on (the script ran in 397 s
on the lab host once the cluster was up; creating the cluster and pulling
images are extra)

**Prerequisites:**

- [12.13](13-operating-an-inference-engine.md): the knee, Little's law, the
  one-card arithmetic and the pinned load block
- [12.14](14-inference-autoscaling-and-cold-start.md): cold start as phases
  and the image volume
- [12.15](15-inference-routing-and-multi-host-serving.md): the prefill and
  decode reading and LeaderWorkerSet
- [12.16](16-sharing-a-gpu-fleet.md): the acquisition table and MultiKueue
- [12.17](17-serving-a-model-on-several-gpus.md): the tensor-parallel rule
  and `serving_calc.py`, which the lab's script imports
- [12.08](08-ml-platform-cost-and-mlops.md): cost per million tokens
- [06.06](../06-production-readiness/06-capacity-and-cost.md): N+1 and zone
  loss as arithmetic
- [01.01](../01-core-workloads/01-pods.md): the security baseline
- [05.02](../05-security/02-pod-security.md): Pod Security levels
- [02.06](../02-networking/06-network-policies.md): NetworkPolicy

**You'll know after this:**

- turn a token-length mix and an SLO into a planning rate, and say which
  knee and mix that rate rests on
- compute GPUs per replica by a rule, from the weights and the KV cache each
  GPU must hold
- size replicas, N+1 and a zone loss when one replica is a whole node
- size a region set so that losing one region does not break the peak
- price SLO-met tokens across GPU classes from cited, dated prices
- decide between a reserved base and burst capacity, and read the break-even
- price a spot interruption with a measured restart time
- read an engine's metric names against the SLIs of 12.13, and size the
  network a prefill/decode split needs

<!-- tags: llm-serving, capacity-planning, finops, inference, vllm, sglang,
kv-cache, disaggregation, security, networkpolicy, k6 -->

## Why this exists

The hands-on part of this chapter runs on a CPU stand-in,
`llm-d-inference-sim`. Its latencies are configured, not measured. The shape
of a knee is real queueing, so the curve bends the way an engine's does under
load, but its absolute numbers do not transfer to a GPU. GPU prices, GPU
throughput ratios and vendor loader speedups are cited and dated where they
appear. They are never measured here.

Chapters [12.13](13-operating-an-inference-engine.md),
[12.14](14-inference-autoscaling-and-cold-start.md),
[12.15](15-inference-routing-and-multi-host-serving.md) and
[12.16](16-sharing-a-gpu-fleet.md) each hold one piece: the knee, the cold
start, the routing and the prefill and decode reading, and the ways to
acquire GPU capacity. None of them joins the pieces into a plan. A plan
answers a different set of questions: how many replicas, how many GPUs in
each, how many nodes and in which regions, and what the fleet costs per token
that met its SLO. This chapter answers those questions in order. It links to
each piece instead of repeating it.

## Mental model

A plan is a chain. Each step takes one input from the step before it.

1. **Planning rate.** Start from the forecast peak and the SLO. The planning
   rate is the request rate that one replica can hold while it meets the SLO,
   at a stated token-length mix. Read it from the knee of the load curve, not
   from the engine's best throughput. A knee measured on short prompts does
   not describe long ones, so the mix goes into the plan next to the number.
2. **Replicas.** Replicas = forecast peak / planning rate, rounded up.
3. **GPUs per replica.** Memory sets this. Each GPU in a replica holds its
   share of the weights, plus its share of the KV cache for the concurrency
   the plan assumes. For
   [Qwen2.5-32B-Instruct](https://huggingface.co/Qwen/Qwen2.5-32B-Instruct)
   in BF16 the derived KV figure is 262,144 bytes per token, and the weights
   come to about 61 GiB (32,763,876,352 parameters at two bytes each,
   derived).
4. **Nodes.** Pack the GPUs into nodes, then add headroom so that losing one
   node does not drop the fleet below the planning rate. That is N+1 at the
   node level. A zone-loss check does the same at the zone level.
5. **Regions.** Each region carries its own traffic and a share of failover.
   A round trip between regions is a latency input, not a throughput input.
6. **Price.** Cost is the fleet's price over the tokens that met the SLO in
   the same period. Tokens that missed the SLO are not served tokens, so they
   do not go in the denominator.

Each input in this chain is either measured in your own lab or cited with a
date. Throughput per GPU is cited, not measured, and so is every price. A
plan that does not record the date and region of its price is not yet a plan.

Start-up time sets the headroom. A replica that takes T seconds from request
to Ready cannot absorb a rise in demand that comes faster than T. The fleet
must therefore hold, ahead of demand, the capacity the forecast says it will
need within T. [12.14](14-inference-autoscaling-and-cold-start.md) breaks
start-up into phases, and this chapter takes its T from that breakdown, not
from a number in this text. The section "Start-up as a capacity input" turns
T into a replica count.

The engine changes the numbers, not the chain. Each engine names its queue
and latency metrics differently, so a plan records the engine and its version
with every rate it uses, and a knee read from one engine does not transfer to
another without a new measurement.

Disaggregation splits prefill and decode into separate pools. Each pool is
then sized by its own limit, which is the point of the design. vLLM's own
page on disaggregated prefilling marks the feature experimental and says it
"DOES NOT improve throughput". Its stated reasons are tuning TTFT and ITL
separately, and controlling tail ITL. A plan that adds a second pool should
justify it by those reasons and not by a hoped-for gain in tokens per second
([vLLM disaggregated prefilling][e25]).

## Threats and controls

The threats here belong to the fleet, not to one container. Each one appears
when a plan adds a pool, a shared cache, a loader or a number that nobody
checked.

| Threat | Control | Source |
|---|---|---|
| KV cache sent from prefill to decode is unencrypted, over the connector's own ports | Default-deny NetworkPolicy between the pools. Allow only the pool pair, and only the ports the connector uses: for NIXL, `VLLM_NIXL_SIDE_CHANNEL_PORT` (default 5600, plus one port per data-parallel rank); for Mooncake, `VLLM_MOONCAKE_BOOTSTRAP_PORT` (default 8998). The transfer's data plane is separate and those pages do not list its ports. Do not publish any of them. | [vLLM security guide][e1], [NIXL connector][e20], [Mooncake connector][e21] |
| A shared prefix cache or offload tier serves one tenant's prefix to another | A per-request `cache_salt`, so only requests with the same salt share a cached prefix. The gateway derives the salt from the authenticated tenant and never from client input, and the salt must not be guessable: requests share a prefix only when they agree on a salt, so a salt the client chooses isolates nothing. [12.09](09-securing-llm-serving-and-model-supply-chain.md) names the cross-tenant case under LLM02, cited and not run. | [vLLM prefix caching][e-pc] |
| A streaming loader reads weights from object storage with a broad credential | A dedicated ServiceAccount, bound to a bucket-viewer role only (the GKE page cited here shows the Workload Identity binding, which this guide does not run). Weights come from an `oci://` modelcar pinned by digest, never `latest`. For bucket weights a digest means nothing to a streaming load, so check a checksum or use object versioning before serving. | [Run:ai streamer on GKE][x10], [KServe modelcar][x16] |
| `/metrics` and `/kv_event_sources` on an engine are open endpoints | Both share the API port, so a NetworkPolicy can only limit which Pods reach the engine at all (the router or gateway and Prometheus). To hide `/metrics` from API clients, put a proxy or router in front that exposes only the API paths, or bind metrics to a separate listener if the engine offers one. | [vLLM security guide][e1] |
| A planning script guesses a price or a throughput | No defaults. Every number is an argument, and every argument has a dated source. | This chapter's script |
| A planning tool runs with more access than it needs | The baseline applied to a tool: no network, a read-only root filesystem, no capabilities and a non-root user. It does not stop a wrong number. | [Baseline in 01.01](../01-core-workloads/01-pods.md#baseline) |

The vLLM security guide lists KV cache transfer among the communications that
are insecure by default, and its PyTorch Distributed note says messages are
sent unencrypted and connections are accepted from anywhere without checks.
The guide also lists a KV port of 14579. At v0.35.0 that value is the
`kv_port` field inside the `--kv-transfer-config` JSON, and it matters only to
a connector that uses it ([kv_transfer.py][e-kvt]). It is not a command-line
flag: `--kv-ip` and `--kv-port` appear in the guide's text, but
[arg_utils.py][e-args] defines `--kv-transfer-config` and neither of them. The
NetworkPolicy rows are therefore not optional for a fleet that runs prefill
and decode apart on a shared cluster, and they must name the ports of the
connector in use.

What the lab shows of these controls is narrower than the table. It applies a
default-deny policy with explicit allows for k6 and Prometheus (step 1). In
step 2 it sends one request from a Pod that no allow rule names, and the
request gets no answer, while the same request from the Prometheus Pod is
answered. That shows which Pods can reach port 8000, and nothing finer. The
request asks for `/health/ready`, and `/metrics` sits on the same port as the
API, so a NetworkPolicy cannot allow one path and deny the other. The lab also
runs the capacity script with no network, a read-only root and no capabilities
(step 6), which is the baseline row for a tool. Its simulators open no KV
port, so the first row rests on the cited guide and connector pages. The
second and third rows are not exercised: the lab has no shared cache and no
loader.

The controls are not new. The baseline in
[01.01](../01-core-workloads/01-pods.md) and the NetworkPolicy in
[02.06](../02-networking/06-network-policies.md) apply to every pod here.
The five rows are the ones that a fleet adds.

## Diagrams

### From a forecast to a bill (Mermaid)

```mermaid
flowchart LR
  f["Forecast peak<br/>and SLO"] --> r["Planning rate<br/>knee at a stated mix"]
  r --> rep["Replicas<br/>peak / rate, rounded up"]
  rep --> g["GPUs per replica<br/>weights and KV per GPU"]
  g --> n["Nodes<br/>N+1 and zone loss"]
  n --> reg["Regions<br/>own traffic and failover"]
  reg --> p["Price<br/>per SLO-met token"]
```

Each box takes its input from the box before it. A change on the left moves
every box to its right.

### What a P/D request moves (ASCII)

A request with an n-token prompt does two things in two pools. The prefill
pool runs the prompt and builds its KV cache. The KV cache then crosses the
link to the decode pool, which streams the reply.

```
  client
    |  request: n prompt tokens
    v
  +----------------------+   KV cache for n tokens  +---------------------+
  | prefill pool         |=========================>| decode pool         |
  | runs the prompt      |   n x 262,144 bytes      | streams the reply   |
  +----------------------+   (32B BF16, derived)    +---------------------+
                                                         |
                                                         v
                                                    output tokens
```

For a 2,000-token prompt on that model, the KV cache is 2,000 x 262,144
bytes, which is 524,288,000 bytes or 500 MiB (derived). The transfer carries
the full prompt, not only the part that missed the prefix cache.

The first token waits for both the prefill and the transfer:

```
  request                 prefill done              KV in decode pool
     |                         |                             |
     |<------- prefill ------->|<-------- transfer -------->|  first token
     |                                                       |
     |<------------------------ TTFT ----------------------->|
```

The simulator uses these formulas for the same split. Queue wait before the
request reaches a pool is not in them.

```
prefill  = prefill-overhead + (n - n_cached) x prefill-time-per-token
transfer = n x kv-cache-transfer-time-per-token
TTFT     = prefill + transfer
```

The formulas and flag names come from the
[llm-d-inference-sim latency page][x-lat]. Its numbers are configured, so the
split shows the shape of the cost and not its size on a GPU.

## From a knee to replicas

[12.13](13-operating-an-inference-engine.md) runs the sweep. It has the
closed-model users, the knee rule, Little's law, the metric names and the
pinned k6 block. This section does not teach the sweep again. It runs the same
sweep with a token-length mix in place of short prompts, and then it turns the
two curves into a replica count. The commands and their output are in the
hands-on part, and each subsection below names the step that produced its
numbers.

The knee rule is the one from 12.13: the smallest concurrency whose doubling
adds under 10 percent throughput.

### A token-length mix, and where it comes from

The short-prompt sweep is the baseline. The second sweep uses a mix. The mix
is a stated synthetic distribution, not a public dataset. It has three
classes, and each length is drawn uniformly within its range:

- chat, 75 percent of requests: 20 to 100 prompt tokens and 16 to 64 output
  tokens;
- RAG, 22 percent: 400 to 1,200 prompt tokens and 64 to 192 output tokens;
- long, 3 percent: 2,500 to 3,500 prompt tokens and 32 to 128 output tokens.

A seeded generator draws the lengths, so a rerun draws the same requests. The
average request is about 311 prompt tokens and 61 output tokens (derived from
the class shares and the middle of each range). A real mix would come from
your own traffic. Public traces can stand in for one, but check their licence
before you use them.

The simulator counts tokens with an in-process regex tokenizer. Without a
render URL, one word is one token. The lengths above are therefore word counts
inside the lab. A real model's tokenizer counts the same text in its own way,
so the lab keeps the shape of the mix and not its exact token counts. The
tokenizer is described in the [simulator's tokenization notes][x-tok].

The simulator's `per-token` latency calculator makes prefill follow the prompt
length:

```
prefill = prefill-overhead + (n - n_cached) x prefill-time-per-token
decode  = (output tokens - 1) x inter-token-latency
```

The load factor scales the GPU-bound parts. Here the calculator is set to a
prefill-overhead of 30 ms, a prefill-time-per-token of 2 ms, an
inter-token-latency of 25 ms, a load factor of 1.5 and `max-num-seqs` 4. The
[latency model][x-lat] has the full formulas.

The sweep runs 1, 2, 4 and 8 users against two engines at the same time:
one fed short prompts only and one fed the mix. Each point is read from the
engine's own time-to-first-token histogram over a 30 s window (steps 4
and 5).

Both knees sit at 4 users, so the knee rule alone does not separate the two
classes. At the knee, short prompts reach 2.276 requests per second with a
TTFT p95 of 0.47 s. The mix reaches 1.241 requests per second at the same user
count, and its TTFT p95 there is 4.19 s, roughly 9 times as long (a ratio of
interpolated p95s). Past the knee, short prompts barely move (2.276 to 2.345
requests per second) while their TTFT p95 climbs to 3.62 s. The mix loses
throughput past the knee: 1.241 falls to 1.069 requests per second while its
TTFT p95 climbs to 8.50 s.

The knee says where throughput stops growing. The SLO says which point you can
afford. The next subsection uses the SLO.

### A planning rate from the SLO

The planning rate is the best throughput at or below the knee whose TTFT p95
meets the SLO. The SLO here is 2.5 s. That is a histogram bucket edge, so the
check `p95 <= 2.5 s` is exact: the bucket count at 2.5 s says whether 95
percent of requests finished within it. The p95 values the lab prints are not
exact. Prometheus interpolates linearly inside a bucket, so a printed 2.46 s
says only that the p95 lies in the 1.0 to 2.5 s bucket. The forecast peak is
12 requests per second. Step 7 of the lab runs the capacity script on each
sweep:

- For short prompts the planning point is 4 users, the knee itself: 2.276
  requests per second at a TTFT p95 of 0.47 s.
- For the mix it is 2 users, below the knee. At 4 users the mix's TTFT p95
  is 4.19 s, which breaks the SLO, so the best point that meets it is the one
  before: 0.793 requests per second at 2.46 s.

The replica count is the peak divided by the planning rate, rounded up:

- short prompts: ceil(12 / 2.276) = 6 replicas;
- the mix: ceil(12 / 0.793) = 16 replicas.

The absolute rates come from a simulator and will not hold on your hardware.
The ratio is the transferable result: the mix needs about 2.7 times as many
replicas for the same peak. Plan with your own sweep and your own mix.

[06.06](../06-production-readiness/06-capacity-and-cost.md) makes the case
that a planning rate sits below the knee for a reason. Past the knee the tail
climbs, and a plan at the knee leaves no room for a burst.

The script refuses when no point meets the SLO. With an SLO of 0.1 s it
prints `refuse to plan`. That run is a deliberate failure in the lab, so the
refusal is checked, not assumed.

### GPUs per replica

The rule, in one line: the smallest valid tensor-parallel degree that keeps
weights plus KV cache per GPU within 90 percent of GPU memory. A degree is
valid when it divides the attention heads and either divides the KV heads or
is a multiple of them. Above the KV heads each KV head is replicated, so the
KV share per GPU stops shrinking. The script does not restate that rule. It
imports `tensor_parallel_choices` from `serving_calc.py`, the calculator
[12.17][c17] ships in `examples/serving-calc`, and tries the valid degrees up
to 64. Its `tp` command lists them for any model: `python3 -I serving_calc.py
tp llama-3.1-70b`. The script therefore needs the model's attention heads as
well as its KV heads. The derivation is in 12.17.

The capacity script has a test for the cache arithmetic against 12.13's table
row. A 24 GiB card at 0.90 leaves room for 138,839 tokens for
Qwen2.5-7B-Instruct, and `test_cache_room_matches_12_13_table` checks it. The
lab runs the whole suite of 24 tests (step 6).

Three cases ran, with weights counted at two bytes per parameter. The first
model is Qwen2.5-7B, with 7,615,616,512 parameters, 57,344 KV bytes per token
and 4 KV heads. The second and third are
[Qwen2.5-32B-Instruct][e16], which is Apache-2.0. It has 32,763,876,352
parameters, 64 layers, 8 KV heads and a head size of 128. Those values give
262,144 KV bytes per token.

| Case, on 80 GiB GPUs | Tensor-parallel | GiB per GPU | Cache room (tokens) |
|---|---|---|---|
| 7B, 64 sequences of 2,048 tokens (131,072) | 1 | 21.2 | 1,082,558 |
| 32B, 64 sequences of 4,096 tokens (262,144) | 2 | 62.5 | 339,855 |
| 32B, 32 sequences of 32,768 tokens (1,048,576) | 8 | 39.6 | 2,109,327 |

The usable budget is 72.0 GiB per GPU, which is 90 percent of 80 GiB. The 7B
model fits on one GPU. The 32B model at 64 sequences of 4,096
tokens needs two. At 32 sequences of 32,768 tokens it needs eight, which is a
whole 8-GPU node. For 40 attention heads and 8 KV heads, the valid degrees up
to 64 are 1, 2, 4, 8 and 40. The script takes the smallest one that fits. A
case that needs more than 8 GPUs therefore gets 40, not "no degree fits".

The degree sets the replica's shape. A 7B replica takes one GPU, so a node of
8 GPUs holds 8 replicas. A 32B replica at 32,768 tokens takes a whole node.
That difference drives the next subsection.

### N+1 and a zone loss when a replica is a node

The method is in [06.06][sec7], which works through N+1 and zone loss as
arithmetic. This section uses it without repeating the derivation. The
steps are these:

- nodes = ceil(replicas / replicas per node);
- N+1 adds one node, so that one node may fail;
- a zone may fail when the other zones alone hold the nodes.

The test `test_matches_06_06` reproduces 06.06's example: 16 Pods, 4 per node,
3 zones. That gives 4 nodes, 5 with N+1, and 6 nodes for a zone loss, which
carry 24 Pods.

Step 7 runs the same arithmetic on a 7B fleet of 16 replicas (the mix's
replica count) and on 9 replicas of the 32B model at 32,768 tokens. For the
7B fleet, sixteen replicas at 8 per node fill two nodes. N+1 adds a third,
and a zone loss also needs 3 nodes, 24 GPUs.

The 32B case shows the cost of a whole-node replica. Nine replicas need nine
nodes. N+1 adds one node, which is 8 GPUs for one spare replica. A zone loss
needs 15 nodes, or 120 GPUs. The zone figure follows the 06.06 method. Each
surviving zone holds ceil(9 / 2) = 5 nodes, and 3 zones times 5 is 15. That is
15 / 9, about 1.67 times the fleet.

When a replica is a node, one spare replica costs 8 GPUs, and a zone loss
multiplies the fleet by 1.67. Size the spare for the zone, not for one node.

### Multi-region capacity

This is one subsection, and it covers capacity only. Traffic that is served in
more than one region at once is a separate topic.

With R regions, each region runs at most (R-1)/R of its capacity in normal
load, so that the other regions can carry one region's share if it fails.
Each region therefore holds ceil(peak / (R-1)) replicas. Step 8 runs three
cases for a peak of 12 replicas, using the mix's planning TTFT p95 of 2.46 s
and the East US to West US 2 round trip of 71 ms:

| Regions | Replicas each | In all | Normal load |
|---|---|---|---|
| 2 | 12 | 24 | 50 percent |
| 3 | 6 | 18 | 67 percent |
| 4 | 4 | 16 | 75 percent |

More regions mean fewer replicas in total, and a higher normal load in each
region.

The price is the round trip. Azure's published P50 round trips are 8 ms from
East US to East US 2, 71 ms from East US to West US 2 and 83 ms from East US
to West Europe. The page was updated on 2026-08-20. Source: [Azure network
latency][azure].

The script adds the 71 ms round trip to the mix's TTFT p95 of 2.46 s and
prints 2.531 s. Read that sum with care. The 2.46 s is an interpolated
estimate inside the 1.0 to 2.5 s bucket, so the p95 is known only to be at
most 2.5 s, and adding 71 ms to it can exceed the SLO. The 0.031 s overshoot
is not a measurement. The sum shows that a failover can spend the SLO on the
round trip alone, before any queueing. So a failover needs its own latency
budget, with its own number, set with a finer bucket near the SLO. This
section does not set that number. The lab has one cluster, so no real
failover ran: the 71 ms is an input added by arithmetic.

What moves across regions without a user waiting on the round trip is batch
work. [12.16](16-sharing-a-gpu-fleet.md) covers MultiKueue for batch. The
active-active mechanics, which serve traffic in more than one region at once,
are in [13.03][mr13] and [14.11][mr14].

## Cost: SLO-met tokens per dollar

A fleet is bought by the GPU-hour and sold by the token. This section turns
the first into the second, for the traffic shape the lab uses, and says how
far the result can be trusted.

The unit is USD per million SLO-met tokens. Do not confuse it with goodput.
[12.13](13-operating-an-inference-engine.md) uses goodput for the share of
requests that meet their SLOs, a ratio with no price. This section prices
tokens.

The formula comes from [12.08](08-ml-platform-cost-and-mlops.md), which gives
cost per million tokens as price times GPUs, divided by tokens per second
times utilisation times 3600, times 1e6:

```text
cost per million tokens
  = price x GPUs / (tokens per second x utilisation x 3600) x 1e6
```

This section changes one term. The lab's cost command takes an SLO factor and
no utilisation, so its denominator is tokens per second times the SLO factor
times 3600:

```text
SLO-met cost per million tokens
  = price x GPUs / (tokens per second x SLO factor x 3600) x 1e6
```

The SLO factor is the throughput at the planning point over the sweep's
maximum throughput. For the mix it is 0.64. For short prompts only it is
0.97. Both come from the lab's simulated engine, so they carry only the shape
of the queueing from the stand-in. The size of the factor is not a measurement
of any real engine.

The throughput is NVIDIA's, and it is not the mix's. NVIDIA's figures are for
1000 input and 1000 output tokens, written ISL/OSL 1000/1000. The lab's mix is
not that shape. Read the result as an order-of-magnitude check, not as the
cost of this traffic.

### Three GPU classes, from cited prices

The prices were read on 2026-12-16. The Azure figures come from the
[Azure Retail Prices API][x26], region westus, per 8-GPU VM per hour. A
reservation's unit price is the whole term, not an hourly rate. The
[API reference][x26b] shows 25007.0 for a 1 Year E64 v4 in its sample. So a
reservation is divided by the term's hours (8,760 for one year, 26,280 for
three) and by the 8 GPUs to get a rate.

- ND96isr H100 v5: on demand 127.816, spot 23.620397, 1-year reservation
  716,588, 3-year reservation 1,474,603.
- ND96isr H200 v5: on demand 110.24.

Per GPU-hour, derived from those (step 8):

- H100: 15.977 on demand, 2.953 spot, 10.225 on a 1-year reservation, 7.014
  on a 3-year reservation.
- H200: 13.780 on demand.

Region matters. East US lists the H100 on demand at 98.32 per VM, which is
12.290 per GPU-hour (derived here), against 15.977 in westus.

Lambda's [pricing page][x27] gives per GPU-hour rates with no effective date
on the page. The H100 SXM is 4.89 (1x) and the GH200 is 2.59. The page lists
no H200 and no numeric reserved price.

Throughput is vendor-reported. The
[TensorRT-LLM performance overview][x28], last updated 2025-09-15, gives
Llama 3.1 8B FP8 at 1000 input and 1000 output tokens. Output tokens per
second: H100 14,991.62, H200 17,162.49, GH200 16,352.99. These are
v0.21-era benchmarks. The ratios are H200 over H100 1.145 and GH200 over H100
1.091. For Llama 3.3 70B FP8 at TP2 the H100 gives 4,181.06 and the H200 gives
4,773.33, a ratio of 1.142. The page has no FP8 rows for B200 or GB200, which
it lists only at FP4, so this section makes no B200 comparison.

Step 8 ran the cost command for four rows at the mix's factor of 0.64, one GPU
each:

| Row | USD per GPU-hour | Tokens per second | USD per million SLO-met tokens |
|---|---|---|---|
| Azure H100 on demand | 15.977 | 14,991.62 | 0.4626 |
| Azure H200 on demand | 13.78 | 17,162.49 | 0.3485 |
| Lambda H100 SXM | 4.89 | 14,991.62 | 0.1416 |
| Lambda GH200 | 2.59 | 16,352.99 | 0.0687 |

Read the rows together. The provider moves the answer more than the GPU class
does. The same H100 costs 0.4626 USD per million SLO-met tokens on Azure and
0.1416 on Lambda, a factor of about 3.3 (derived). H200 on Azure comes out at
0.3485 because its GPU-hour price is lower and its throughput is 14 percent
higher (the ratio is 1.145). That is a factor of 1.3 between the two Azure
classes, against 3.3 between the two providers for one class. Price the
provider before you price the GPU.

### A reserved base and a burst

A reservation is paid for across its whole term, whether or not the replica
runs. It costs less than on demand only when the replica runs for enough of
the day. Break-even is the reserved price over the on-demand price. For the
1-year H100 that is 10.225 / 15.977, or 64.0 percent of the day (derived; the
script prints 64.0%). The script reserves a replica level when that level runs
for at least the break-even share of the day.

Step 8 prices two days, with one GPU per replica. In the first, 20 hours at
2 replicas and 4 hours at 6:

- on demand for everything costs 1,023 USD a day;
- reserving the peak of 6 costs 1,472 USD;
- a reserved base of 2, with on-demand burst above it, costs 746 USD.

The second day is a short peak: 2 hours at 4 replicas and 22 hours at none.
The script reserves nothing. On demand costs 128 USD, against 982 USD for
reserving the peak. Commitments buy a floor, not a peak.

### A spot interruption

Spot is cheaper per hour, but each interruption costs time. The lost time per
interruption is the restart plus the redo of in-flight work. The restart of
25.33 s is taken from [12.14](14-inference-autoscaling-and-cold-start.md): its
measured 25,330 ms to Ready, on its stand-in, of which 20 s is a configured
warm-up. The redo of 30 s is an input. A 300 s restart is also an input,
standing in for a slow real load. It is not a measurement.

With the 25.33 s restart the lost time is 55.33 s per interruption. Spot at
2.953 breaks even with on demand at 15.977 at 287.0 interruptions an hour.
With the 300 s restart the lost time is 330 s, and the break-even falls to
48.1 interruptions an hour. The script bills the lost seconds at the spot
rate, which is how those break-even figures come out. At one interruption an
hour, spot costs 2.998 USD per GPU-hour with the short restart and 3.223 with
the long one.

Read those break-evens as arithmetic, not as operating points. The formula
adds the lost seconds on top of a productive hour, and an hour holds only
3600 / 330 = 10.9 interruptions of 330 s (derived). Past that rate the
machine would spend the whole hour restarting. The result that carries over
is the one at one interruption an hour: the saving is large, and a restart
that is 12 times longer moves the spot price by 0.225 USD per GPU-hour.

So the real cost of spot for batch inference is the missed deadline, not the
money. A job that must finish by a set time needs its work checkpointed, so
that an interruption costs the redo and not the whole run. The spot row of the
[acquisition table in 12.16][c16-gpus] says the job must survive a sudden stop
and points to checkpointing, which [12.04](04-distributed-training.md)
covers.

### Build against an API

The other option is a hosted API. Claude Haiku 5.5 costs 0.10 USD per million
input tokens and 0.50 USD per million output tokens for prompts up to 100,000
tokens, as read on 2026-12-16 from the [pricing page][x29]. The mix averages
about 311 prompt tokens and 61 output tokens a request. One Lambda H100 SXM at
4.89 USD per GPU-hour, producing 14,991.62 output tokens per second, breaks
even with that API at 9.0 percent utilisation of the GPU (step 8). Read this
as a price comparison only, not a quality one: it says nothing about whether
the two give answers of the same quality. The throughput is also for a
different shape, 1000 input and 1000 output tokens on Llama 3.1 8B, so the 9.0
percent is a rough figure.

## Start-up as a capacity input

Two numbers in this chapter depend on how long a replica takes to become
Ready. Scale-up headroom is the spare capacity a fleet holds while new
replicas start. The interruption cost above is a restart. Both scale with
start-up time: a slower start means more headroom to hold and more time lost
per interruption.

Headroom turns into replicas with one derived line, where T is the measured
time to Ready:

```text
replicas held ahead of demand
  = ceil(growth in requests per second over T / planning rate)
```

A worked case, with an assumed demand rise of 0.5 requests per second every
second and T = 25.33 s (the stand-in start from 12.14): the rise over T is
0.5 x 25.33 = 12.665 requests per second. On the mix's planning rate of 0.793
requests per second that is ceil(12.665 / 0.793) = ceil(15.97) = 16 more
replicas, held before the rise starts (derived). The 0.5 is an input, and a
real engine's T is longer than the stand-in's. The script does not compute
scale-up headroom. The line above is arithmetic only.

[12.14](14-inference-autoscaling-and-cold-start.md#cold-start-as-phases)
splits start-up into phases. Start from that split; this section does not
repeat it. It adds what the loaders and caches change: the load phase, and
what a cache lets a replica skip.

### Read, load, compile, warm up

Start-up has four phases, in order.

- **Read** is bytes over the source bandwidth. The source may be object
  storage, a volume or a registry, and the network to it sets the limit.
- **Load** places the tensors in GPU memory.
- **Compile** is `torch.compile`, which traces and compiles the model.
- **Warm-up** is graph capture and the first requests.

The lab measured no phase on a real engine. The only start-up figures it uses
come from 12.14's stand-in engine. A phase split for a real engine needs a
measurement on that engine.

### Loaders

Everything in this subsection is cited, not run. The figures are
vendor-reported and are labelled as such.

- **Run:ai Model Streamer.** Select it with `--load-format runai_streamer`, or
  `runai_streamer_sharded` for weights that are already sharded. Set reader
  threads with `--model-loader-extra-config '{"concurrency":16}'`, and cap the
  CPU buffer with `memory_limit`. Sources are local disk, S3, GCS and Azure
  Blob. The [vLLM page][x-rs] gives no numeric speedup.
- **GKE.** The [GKE page][x10] asks for vLLM 0.11.1 or later for GPUs, weights
  in safetensors in a `gs://` bucket, and Workload Identity Federation. It
  says the streamer is "up to six times faster".
- **NVIDIA benchmark, 2025-09-16.** The [NVIDIA blog][x9] loads Llama 3 8B
  (15 GB) on one A10G with a GP3 SSD. The Hugging Face safetensors loader
  takes 47.99 s. Tensorizer takes 50.74 s with one reader and 16.11 s with 16.
  The Model Streamer takes 47.56 s at concurrency 1 and 14.34 s at 16. At one
  thread the streamer is no faster than the default. The gain comes from
  concurrency, and the benchmark was bounded by the 1,000 MiB/s disk.
- **fastsafetensors.** Select it with `--load-format fastsafetensors`. It uses
  GPU Direct Storage. The [paper][x11] reports 4.8x to 7.5x faster loads. The
  figure is author-reported. The [vLLM page][x-fs] describes the flag.
- **Tensorizer.** Select it with `--load-format tensorizer`, and set
  `num_readers` in `--model-loader-extra-config`, for example
  `'{"deserialization_kwargs": {"num_readers": 2}}'`. Serialise the weights
  first with the example script named on the [tensorizer page][x-tz]. The page
  gives no number.

Security: the streamer reads the bucket with a credential. Give that
credential its own ServiceAccount with a viewer role, so the loader can read
the weights and nothing else. Do not reuse the serving Pod's identity for it.

### Caches: LocalModelCache, modelcar and the compile cache

Everything in this subsection is cited, not run.

KServe's LocalModelCache, `serving.kserve.io/v1alpha1` in KServe v0.21.0,
caches a model on node-local volumes that the replicas on that node share. The
API has four kinds: LocalModelCache, LocalModelNamespaceCache,
LocalModelNodeGroup and LocalModelNode. A replica that starts on a node that
already holds the model reads it from the local volume. Its cache is on the
node, not in a network store.

Modelcar is the other route: `storageUri: oci://` with a pinned tag, so the
model arrives as an OCI image. The KServe docs say modelcar is off by default.
The v0.21.0 chart values set `storageInitializer.enableModelcar: true`. Both
statements are in the sources, and an install should check which one applies
to it. Modelcar sits beside the image volume that
[12.14](14-inference-autoscaling-and-cold-start.md#weights-as-an-image-volume)
teaches. Image volumes are stable since Kubernetes v1.36.

vLLM keeps `torch.compile` output under
`~/.cache/vllm/torch_compile_cache/<hash>/rank_0_0`. The root is set by
`VLLM_CACHE_ROOT`, which defaults to `~/.cache/vllm`. A change to a traced file
misses the cache. `VLLM_DISABLE_COMPILE_CACHE=1` turns the cache off. Set
`TRITON_CACHE_DIR` beside it. Put the cache root on a volume that survives a
restart, or every start compiles again. The
[torch.compile design page][tc-design] does not say that CUDA graphs are saved
to disk, so this section does not claim it.

GPU memory snapshots are a separate route. NVIDIA's
[cuda-checkpoint][x17] needs driver 550 or later, and it does not support UVM
memory or IPC memory created with `cuMemExportToShareableHandle`.

## Engines beyond vLLM

The engine paragraph in [12.13][c13] names SGLang and TensorRT-LLM and gives
their licences. This section does not repeat it. It compares what each engine
exposes, so that the service level indicators from 12.13 can be mapped to the
names each engine uses.

### The table {#engine-table}

The rows cover vLLM v0.35.0, SGLang v1.0.0, TensorRT-LLM v1.3.0 with Triton
v2.75.0, NVIDIA Dynamo v1.7.1, and Ray Serve on Ray 2.61.0. Each cell links the
upstream file it came from, at the tag. A cell marked "not checked" was not
read for this section, so the section makes no claim about it.

| Engine | API surface | Metric names for the 12.13 SLIs | Health and graceful shutdown | Kubernetes packaging |
|---|---|---|---|---|
| vLLM v0.35.0 | `/metrics` is an open endpoint, per the [security guide][e1]. `/health` answers 200, or 503 when the engine is dead, and `/health_generate` generates a token ([health.py][e-health]) | TTFT `vllm:time_to_first_token_seconds`; inter-token latency `vllm:inter_token_latency_seconds`; queue `vllm:num_requests_waiting` and `vllm:request_queue_time_seconds`; KV usage `vllm:kv_cache_usage_perc` ([loggers.py][e2]) | `/health` for liveness and `/health_generate?timeout_s=20` for readiness ([k8s guide][e-k8s]). On SIGTERM the API server stops the engine, and `shutdown_timeout` (default 0) is the grace period: 0 aborts in-flight requests, more drains them ([launcher.py][e-launch], [vllm.py][e-vcfg]) | A Deployment with probes in the [k8s guide][e-k8s], which also links a Helm page |
| SGLang v1.0.0 | `/metrics` on the server port, only with `--enable-metrics` ([production metrics][e3]) | TTFT `sglang:time_to_first_token_seconds`; inter-token latency `sglang:inter_token_latency_seconds`; queue `sglang:num_queue_reqs` and `sglang:num_running_reqs`; KV usage `sglang:token_usage`; also `sglang:cache_hit_rate` | `/health`, `/health_generate` (one token) and `/ready`, which answers 200 only when the server accepts new requests and 503 while starting, paused, unhealthy or shutting down ([native API][e-sgl-api]); shutdown not checked | `docker/k8s-sglang-service.yaml` and `docker/k8s-sglang-distributed-sts.yaml` in the [repo][e4] |
| TensorRT-LLM v1.3.0 with Triton v2.75.0 | `trtllm-serve` exposes `/health` and `/metrics`. Its `/metrics` is a beta JSON list of per-iteration stats, not Prometheus text ([trtllm-serve][e5]) | None in Prometheus form from `trtllm-serve`. Triton serves Prometheus on port 8002 at `/metrics`, with `nv_inference_queue_duration_us` for queue time and `nv_inference_first_response_histogram_ms` for first response ([Triton metrics][e6]). The TensorRT-LLM backend adds `nv_trt_llm_*` gauges there: `nv_trt_llm_request_metrics{request_type="waiting"}` for queue, `nv_trt_llm_kv_cache_block_metrics` (`fraction`, `used`, `free`, `max`) for KV, and `nv_trt_llm_disaggregated_serving_metrics` with `kv_cache_transfer_ms` ([backend README][e-tb]). The README was read on `main` of that repository and not matched to TensorRT-LLM v1.3.0. No inter-token series was found in either source | `/health` on `trtllm-serve`; `/v2/health/ready` on Triton, which with `--strict-readiness` (default true) is ready only when all selected models are loaded ([deploy guide][e-triton-deploy]); shutdown not checked | not checked |
| NVIDIA Dynamo v1.7.1 | Frontend: `dynamo_frontend_time_to_first_token_seconds`, `dynamo_frontend_inter_token_latency_seconds`, `dynamo_frontend_queued_requests` ([metrics catalog][e7]). Engine: `trtllm_` names behind `--publish-metrics`, with TTFT and queue time but no inter-token series ([comparison][e8]) | Frontend names as listed. KV usage not checked | Workers drain on SIGTERM: endpoints unregister first, then in-flight requests get a grace period (default 5 s), and the whole drain is bounded by `DYN_RUNTIME_GRACEFUL_SHUTDOWN_TIMEOUT_SECS` (default 900 s) ([graceful shutdown][e9]) | CRDs in `nvidia.com`: `DynamoGraphDeployment` and `DynamoComponentDeployment` are v1beta1, served and storage, with v1alpha1 deprecated. The same directory also has, among others, `DynamoGraphDeploymentRequest`, `DynamoGraphDeploymentScalingAdapter`, `DynamoGraphDeploymentRun` and `DynamoGraphDeploymentCandidate` ([CRD bases][e10]) |
| Ray Serve, Ray 2.61.0 | Ray Serve LLM exposes an OpenAI-compatible API over engine-agnostic backends such as vLLM and SGLang ([Serve LLM][e-ray-llm]) | Generic `ray_serve_num_ongoing_http_requests`, `ray_serve_deployment_processing_latency_ms`, `ray_serve_replica_utilization_percent` and, for queue, `ray_serve_deployment_queued_queries` (requests waiting to be assigned to a replica) ([monitoring][e11]). With Ray Serve LLM, engine metrics, including vLLM's TTFT, TPOT and KV cache utilisation, come out through Ray's metrics endpoint, with a Serve LLM Grafana dashboard ([observability][e-ray-obs]). The names under Ray's endpoint were not checked | The `/-/healthz` route is named in the [config page][e-ray-cfg]; shutdown not checked | KubeRay `RayService` ([production guide][e12]). The guide installs KubeRay for training in [12.04](04-distributed-training.md) and [12.23](23-ray-on-kubernetes.md) runs a `RayService` with KubeRay 1.8.0 on CPU. |

The metric names differ from one engine to the next. The SLI rules in 12.13
name the vLLM series, so each other engine needs its own mapping before those
rules mean the same thing on it. This section does not build that mapping. A
cell that says "not checked" is also listed under "Cited, not run".
Three points need care:

- Triton's first-response histogram is not named TTFT. Check what it measures
  against the TTFT rule in 12.13 before you use it as one.
- Dynamo's engine comparison was verified on vLLM 0.19.0, SGLang 0.5.9 and
  TensorRT-LLM 1.3.0rc9. It is dated and does not cover the tags in this
  table.
- Ray Serve is a serving layer, not an engine. Its LLM support runs vLLM or
  SGLang underneath, so the engine rows are the series that matter for it, and
  the Ray series add queue and replica views around them.

What Dynamo's graph adds is only partly read. The v1.7.1
`DynamoComponentDeployment` CRD ([CRD bases][e10]) lists these component
types: frontend, worker, prefill, decode, planner and epp. A component can opt
into a `DynamoGraphDeploymentScalingAdapter`, which owns its `replicas` so
that HPA, KEDA or the planner can drive scaling through the Scale
subresource. So the graph names prefill and decode pools as first-class parts
and has a planner role. What the planner does with the two pools was not
read, and the graph was not compared with llm-d, so this section claims
neither. Read the planner and operator pages at the tag before you decide.

None of the engines in the table was run for this chapter. The lab ran only
the simulator, described in the hands-on part.

### SGLang on CPU

The SGLang v1.0.0 docs say the CPU backend is enabled and optimised for Intel
Xeon with AMX, 4th generation or newer. Its Intel CPU image tags end in `xeon`.
The tag for this release is `lmsysorg/sglang:v1.0.0-xeon`, pushed to Docker
Hub on 2026-12-01 at 2,112 MiB compressed ([tags][e13]). The CPU docs are in
the [v1.0.0 tree][e14].

Step 10 of the lab checks the host for AMX before it tries the CPU backend. It
prints the CPU model, lists the AMX flags, and stops with a message if
`amx_tile` is missing. The lab host is an Intel Core i3-7100U with no AMX
flags, so the CPU backend did not run there. A GitHub-hosted runner reported
an AMD EPYC 7763 with no `amx` flag and no `avx512` flag ([run][e15]). Neither
machine is a Xeon with AMX, so this chapter has no SGLang CPU number. Do not
read the v1.0.0 CPU docs as a measurement.

As of 2026-12-23: SGLang 1.0.1 moved its CPU images to
`lmsysorg/sglang-cpu`, and it lists an Arm tag, `v1.0.1-arm64`, next to
`v1.0.1-xeon`
([1.0.1 release notes](https://github.com/sgl-project/sglang/releases/tag/v1.0.1)).
The text above is about the Intel image of 1.0.0. That release also had an Arm
CPU tag, `lmsysorg/sglang:v1.0.0-arm64-cpu`
([tags](https://hub.docker.com/r/lmsysorg/sglang/tags?name=arm64-cpu)), so do
not read the text as saying SGLang's CPU images are for Intel Xeon only. No Arm
image was tried here.

## Prefill/decode disaggregation and KV tiers {#disaggregation}

[12.15][c15] covers the prefill and decode split: its reading of it, the
DisaggregatedSet resource, and llm-d's own figure for the gain. This section
does not repeat that. It shows what crosses the link, what the lab measured
on a simulator, how the two pools are scaled, and how the KV tiers are
watched. The scaling signals come from [12.14][c14].

### What a request moves

A request moves its KV cache from the prefill engine to the decode engine. The
bytes are the KV bytes per token times the prompt length.

From 12.13's arithmetic, Qwen2.5-7B-Instruct uses 57,344 bytes of KV cache per
token. A 3,000-token prompt therefore moves 164 MiB. Qwen2.5-32B-Instruct uses
262,144 bytes per token, derived from its [model card][e16] configuration. The
same 3,000-token prompt moves 750 MiB on that model.

The time to move the bytes is the bytes per token divided by the usable link
rate:

```
seconds per token = bytes per token / (link Gbit/s x 1e9 / 8 x efficiency)
```

At 25 Gbit/s and 80 percent efficiency, one prompt token of the 7B model takes
22,938 ns to move. A prefill running at 10,000 tokens per second spends 100,000
ns on each token, so the transfer is 23 percent of it. At 5 Gbit/s the same
token takes 114,688 ns, which is 115 percent of that prefill (step 9).

Two inputs are assumptions, not measurements. The 80 percent efficiency is an
assumption, and so is the 10,000 tokens per second prefill. The share of the
transfer scales with prefill speed. A faster prefill makes the transfer a
larger share. A slow stand-in prefill hides it. So the lab's shares say little
about a real engine.

The KV transfer between engines is a network service, and its ports depend on
the connector. The vLLM security guide lists a KV port, 14579 by default. At
v0.35.0 that is the `kv_port` field in the `--kv-transfer-config` JSON
([kv_transfer.py][e-kvt]), not a flag: `--kv-ip` and `--kv-port` are not
defined in [arg_utils.py][e-args]. The connectors this chapter names use other
ports. NIXL uses `VLLM_NIXL_SIDE_CHANNEL_PORT` for its handshake (default
5600, plus one port per data-parallel rank), and a data plane of its own
([NIXL connector][e20]). The Mooncake usage page lists
`VLLM_MOONCAKE_BOOTSTRAP_PORT` (default 8998), needed on prefiller instances
([Mooncake connector][e21]). The OffloadingConnector is local to the engine
and opens no port. The security guide lists KV cache transfer among the
communications that are insecure by default, and its PyTorch Distributed note
says messages are sent unencrypted ([security guide][e1]). Encryption is not
the control here. The control is network reach: a NetworkPolicy that limits
who can open the connector's ports. The lab's policies use the same shape for
the engines' port 8000, and step 2 shows a request from an unlisted Pod
getting no answer. The simulator opens no transfer port, so the lab does not
show a denied connection to one.

The lab then split prefill and decode across engines on the llm-d inference
simulator, v1.1.0. This is a latency model. It is not a GPU engine, and its
numbers are not engine numbers. The prefill engine takes 0.1 ms per token. Two
decode engines take a per-token KV transfer time with
`--kv-cache-transfer-time-per-token`, one for each link speed. The simulator's
latency model is documented in its [latency simulation][e17] page.

The llm-d manifest for this case, in its [disaggregation README][e18], uses a
routing sidecar. The sidecar sends the prefill hop to the host named in the
`x-prefiller-host-port` header. It also runs a vLLM CPU render container that
supplies the tokenizer. The lab dropped both. A k6 script plays the role of
the sidecar instead:

- The prefill hop sends `kv_transfer_params` with `do_remote_decode: true`,
  and `max_tokens` set to 1.
- The decode hop sends back what the prefill returned. That is
  `do_remote_prefill` and the block IDs, which are strings.

Each prompt length ran three times (step 9). The means, in milliseconds, were:

| Prompt tokens | Prefill | Transfer at 25 Gbit/s | Transfer at 5 Gbit/s |
|---|---|---|---|
| 100 | 42 | 4 | 14 |
| 1,000 | 134 | 25 | 118 |
| 3,000 | 336 | 80 | 350 |

At 3,000 tokens the 25 Gbit/s transfer is 80 of 336 ms, about 24 percent of
the prefill. The 5 Gbit/s transfer is 350 ms, which is 104 percent of the same
prefill. That is close to the 115 percent the arithmetic gave above. The share
rises with prompt length. Derived from the table, the 5 Gbit/s share is 33
percent at 100 tokens and 88 percent at 1,000 tokens.

The model adds no queueing, no hand-off delay, and no interference between
prefill and decode work. Each request is a fixed sum of prefill time and
transfer time. Those effects are the real trade-off in production, so the
table does not show them.

The counter that shows the transfer happening is on the decode engine. Its
`vllm:prompt_tokens_by_source_total` series counts prompt tokens by source. The
decode engine on the 25 Gbit/s link counted 12,354 prompt tokens as
`external_kv_transfer`, and none as `local_compute`. That is the evidence that
the transfer happened. It is not evidence of a speed-up. The timing table is
the only place the lab measured speed, and it measured a model.

### Scaling the two pools

The two pools should not scale on the same signal. Prefill work is about how
long a prompt waits to be processed, so it scales on queue depth and TTFT.
Decode work is about how many sequences fit in KV cache and how fast each
streams its tokens, so it scales on KV usage and inter-token latency. The
signals and the autoscaling loop are in [12.14][c14]. The engine series for
each pool are these.

For the prefill pool, on queue depth and TTFT:

- vLLM: `vllm:num_requests_waiting`, `vllm:request_queue_time_seconds` and
  `vllm:time_to_first_token_seconds`.
- SGLang: `sglang:num_queue_reqs` and `sglang:time_to_first_token_seconds`.
- Dynamo frontend: `dynamo_frontend_queued_requests` and
  `dynamo_frontend_time_to_first_token_seconds`.

For the decode pool, on KV usage and inter-token latency:

- vLLM: `vllm:kv_cache_usage_perc` and `vllm:inter_token_latency_seconds`.
- SGLang: `sglang:token_usage` and `sglang:inter_token_latency_seconds`.
- Dynamo frontend: `dynamo_frontend_inter_token_latency_seconds`. A KV usage
  series for Dynamo was not checked.

What is read and what is not measured. The lab's output has the transfer
counter and the timing table. It has no queue, KV usage or inter-token series
from any engine. The simulator does export `vllm:` names, so those are the
names a pool would scale on, but none of the signals was observed moving a
pool. The lab ran one prefill Deployment and one decode Deployment per link
speed, with no autoscaler attached. So the lab does not measure queue growth
under load, the delay before a new replica is ready, or whether the two
signals move together.

The pools themselves are created and scaled by LeaderWorkerSet and
DisaggregatedSet. Those belong to [12.15][c15], and this section does not
repeat them.

### KV tiers and the metrics that show them working

KV cache can sit in four places: GPU memory, CPU RAM, local NVMe and a remote
store. A tier earns its place only when requests hit it often enough to pay
for the move.

vLLM's OffloadingConnector adds a CPU tier. It is set through
`--kv-transfer-config`. The connector is named `OffloadingConnector`, the role
is `kv_both`, and the size of the CPU tier is `cpu_bytes_to_use` inside
`kv_connector_extra_config`. The value is a byte count you choose from the RAM
the node can spare:

```
--kv-transfer-config '{"kv_connector":"OffloadingConnector","kv_role":"kv_both","kv_connector_extra_config":{"cpu_bytes_to_use":10737418240}}'
```

`TieringOffloadingSpec` adds secondary tiers, and they are staged through the
CPU tier. `FSOffloadingSpec` is a file tier. The [offloading usage page][e19]
describes both. The lab did not run either one.

The metrics that show a tier working are these. Names are at v0.35.0 unless
the entry says `main`.

- `vllm:prompt_tokens_cached_by_source{source=...}`: read this one first. It
  counts prefix-cache hit tokens by the tier that supplied them: `device`,
  `host`, `disk`, `p2p` or `external_unspecified` ([loggers.py][e2]). A rising
  `host` or `disk` count means an offload tier is returning prefixes.
- `vllm:external_prefix_cache_hits`: cached tokens, not blocks, from KV
  connector cross-instance cache sharing. Its pair is
  `vllm:external_prefix_cache_queries`.
- `vllm:prompt_tokens_by_source{source=...}`: prompt tokens split by where they
  came from. The lab's output shows the values `external_kv_transfer`,
  `local_cache_hit` and `local_compute`.
- `vllm:kv_offload_cpu_cache_usage_perc` and
  `vllm:kv_offload_cpu_cache_resident_perc`, on `main` only: the v0.35.0 page
  has neither gauge, so check that your version exports them
  ([`main` page][e19m]). `usage_perc` is transfer pressure, the share of
  chunks pinned by in-flight stores and loads. `resident_perc` is how full the
  tier is. To catch a full tier, alert on `resident_perc`, not on `usage_perc`.
- `vllm:kv_offload_cpu_chunk_evictions_total`: evictions from the CPU tier,
  split by `ever_used`. A climbing count means the tier is smaller than the
  working set.
- `vllm:nixl_xfer_time_seconds`, `vllm:nixl_bytes_transferred`,
  `vllm:nixl_num_failed_transfers` and `vllm:nixl_num_kv_expired_reqs`: the
  NIXL connector's transfer time, bytes, failures, and expired requests. The
  last one is a lease-tuning signal. The [NIXL connector page][e20] lists them.
- `vllm:mooncake_xfer_time_seconds`: transfer time for the Mooncake connector,
  per its [usage page][e21].

Three libraries sit behind these tiers and transfers:

- [NIXL][e22], v1.6.0, is a point-to-point transfer library for inference
  frameworks. Its header is Apache-2.0.
- [Mooncake][e23], v0.3.14, is a KVCache-centric disaggregated architecture
  under Apache-2.0. Its README says Kimi handles 75 percent more requests
  within SLOs. That is a project-reported figure, not one this chapter
  checked.
- [LMCache][e24], v0.5.9, is Apache-2.0. It tiers KV cache across CPU memory,
  local storage and remote backends, and it moves prefill-decode transfers
  through NIXL.

None of the three was run. The metric names above come from vLLM's code and
docs at the links. The lab did not observe them, except the
`prompt_tokens_by_source` counter.

A remote tier, or a NIXL or Mooncake peer, puts KV cache on the network. The
vLLM security guide lists KV cache transfer among the communications that are
insecure by default. This section has not checked the security notes for NIXL,
Mooncake or LMCache. Read them before you open a remote tier, and keep the
connector's ports on a network that only the engines can reach.

### When it does not pay

vLLM's own page on disaggregated prefilling calls the feature experimental. It
says the feature "DOES NOT improve throughput". The reasons it gives for using
it are tuning TTFT and inter-token latency separately, and controlling tail
inter-token latency ([disagg_prefill.md][e25]). Do not adopt it for
throughput.

It does not pay in three cases.

- The link makes the transfer a large share of prefill. The 5 Gbit/s row is the
  example. At 3,000 tokens the transfer was 104 percent of the prefill in the
  table, and the arithmetic gave 115 percent.
- The prompts are short. The 100-token row moved 4 ms at 25 Gbit/s and 14 ms at
  5 Gbit/s, against a 42 ms prefill. Short prompts move few bytes, so the second
  hop buys little.
- A prefix cache already removes the prefill. Then there is little prefill left
  to move to another engine, and the hop has nothing to save.

If the goal is tail inter-token latency, chunked prefill is another option on
one engine. This section does not measure it. The P/D figure for llm-d's own
setup is in [12.15][c15] and is not repeated here.

## Hands-on: a simulated fleet, its capacity script and a P/D run

**Run it with its script.** The blocks below show what
[labs/12-19.sh](../examples/security-lab/labs/12-19.sh) runs, so do not paste
them as they stand.

This lab runs a simulated fleet on a kind cluster. Run it only against a
cluster you own. The script refuses to run unless the kubectl context starts
with `kind-`. It also refuses a remote Docker engine: two guard lines, before
the script asks the engine anything, check `DOCKER_HOST` and the Docker
context.

The engines are `llm-d-inference-sim` v1.1.0. A simulator does not load a
model and does not run on a GPU. It waits for the time its latency model
sets. So the numbers in this lab show how queues and latency move as load
rises. They do not show how fast a model runs on a given GPU.

To run it, create a kind cluster from
`examples/security-lab/kind/cluster-restricted-default.yaml`
([00.07](../00-foundations/07-local-cluster-setup.md) builds it), make its
context current, and run the script from the repository root:

```bash
bash full-guide/examples/security-lab/labs/12-19.sh
```

The script needs `docker`, `kubectl`, `jq`, `awk` and `envsubst`, and a
`date` that prints nanoseconds for `%N`: GNU `date` on Linux, or a recent
macOS (check with `date +%s%N`). It creates
one namespace, `p12-19-fleet`, and deletes it at the end.

### Lab header

- **Tier.** A. The cluster is kind on your own machine.
- **Cluster.** kind, one node, Kubernetes v1.37.0, kind v0.33.0 and kubectl
  v1.37.2.
- **Scripts and evidence.** `examples/security-lab/labs/12-19.sh` (585 lines,
  12 numbered steps), `examples/inference-fleet/fleet.py` and
  `test_fleet.py`, `examples/serving-calc/serving_calc.py` (12.17's
  calculator, copied next to them), and the transcript at
  `examples/security-lab/evidence/12-19.txt`. Paths are relative to
  `full-guide/`.
- **Recording.** Local recording on the lab host, run with the local
  harness, run 5 of 5. The host runs Ubuntu with 4 vCPU and about 7 GiB of
  memory. The node runtime is containerd 2.3.4. etcd runs with
  `unsafe-no-fsync`, because the host disk is slow. Do not copy that etcd
  setting to a cluster you keep.
- **Images.** Pinned by digest, with the tag in a comment. The digests come
  from `docker buildx imagetools inspect` on the lab host. The script sets
  them at the top, shown after this list.
- **Memory.** The node container read 988 MiB, 1.079, 1.098 and 1.108 GiB
  at 45 s into the 1, 2, 4 and 8 user points. Both k6 Jobs and both engines
  were busy at those points. At the end of the run, with five engines and Prometheus up,
  it read 1.139 GiB. Step 11 shows the figures.
- **Cleanup.** The lab deletes the namespace `p12-19-fleet` at the end.
- **Run time.** The script ran in 397 s in run 5, with the kind cluster
  already up. The last line of the transcript prints it.
- **What did not work the first time.**
  - Run 1 ran on a runner, because the host was full. It passed its checks,
    but it printed the mix columns of the side-by-side table from the wrong
    fields. It used a fixed TTFT for the region step, and it sampled no
    memory under load.
  - Run 2 failed in 20 s. `REPO` was computed after `cd`, and `$0` is
    relative on a runner.
  - Run 3 ran on the lab host and failed no check. It was the recording
    until the review asked for a request that a policy denies.
  - Run 4 added that request to step 2, ran on the lab host and failed no
    check. It was the recording until the second review.
  - Run 5 is the recording in the evidence file. It ran on the lab host after
    the second review, which made the sweep's header insert portable and put
    `serving_calc.py` in the capacity script. It failed no check. Its sweep
    numbers differ a little from run 4's, because the simulator's queueing is
    not repeatable to the last digit, so every figure in this chapter is
    run 5's.

The images, as the script sets them:

```bash
SIM_IMAGE=ghcr.io/llm-d/llm-d-inference-sim:v1.1.0@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617 # v1.1.0
K6_IMAGE=grafana/k6:2.4.0@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276 # 2.4.0
PROM_IMAGE=quay.io/prometheus/prometheus:v3.17.0@sha256:6f3b8b7ead4fb2d146b89503b5d244ee51dfa58316badee0fabbbca78c141438 # v3.17.0
PY_IMAGE=python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 # 3.12-slim, index digest
```

### Part 1: the cluster, five engines and the mix

Step 1 creates the namespace. The script first checks the kubectl context,
which must start with `kind-`. The namespace is `p12-19-fleet`, and it
carries the three Pod Security labels for `restricted`: enforce, audit and
warn. The baseline fields behind those labels are explained in
[01.01](../01-core-workloads/01-pods.md) and
[05.02](../05-security/02-pod-security.md). This chapter does not teach them
again.

The step also applies four NetworkPolicies. The first is `default-deny`. The
second, `allow-dns`, lets the namespace reach DNS. The third,
`clients-to-engines`, lets the k6 and Prometheus Pods reach the engines on
`app=sim`, port 8000. The fourth, `engines-from-clients`, is the matching
ingress rule on the engines. The NetworkPolicy model is in
[02.06](../02-networking/06-network-policies.md). This is `namespace.yaml`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p12-19-fleet
  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/enforce-version: latest, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/audit-version: latest, pod-security.kubernetes.io/warn: restricted, pod-security.kubernetes.io/warn-version: latest}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-19-fleet}
spec: {podSelector: {}, policyTypes: ["Ingress", "Egress"]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: p12-19-fleet}
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: clients-to-engines, namespace: p12-19-fleet}
spec:
  podSelector: {matchExpressions: [{key: app, operator: In, values: [k6, prom]}]}
  policyTypes: ["Egress"]
  egress: [{to: [{podSelector: {matchLabels: {app: sim}}}], ports: [{protocol: TCP, port: 8000}]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: engines-from-clients, namespace: p12-19-fleet}
spec:
  podSelector: {matchLabels: {app: sim}}
  policyTypes: ["Ingress"]
  ingress: [{from: [{podSelector: {matchExpressions: [{key: app, operator: In, values: [k6, prom]}]}}], ports: [{protocol: TCP, port: 8000}]}]
```

```bash
kubectl apply -f namespace.yaml
kubectl get ns "$NS" -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```
kubectl context: kind-lab-12-19
```

<!-- gate: output -->
```
namespace/p12-19-fleet created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-dns created
networkpolicy.networking.k8s.io/clients-to-engines created
networkpolicy.networking.k8s.io/engines-from-clients created
NAME           STATUS   AGE   ENFORCE
p12-19-fleet   Active   0s    restricted
```

The first block is the context check the script prints before it changes
anything. The second is the apply, and the namespace reads `restricted`.

Step 2 starts the engines. Each engine is a ServiceAccount, a Deployment and a
Service, from one template, `sim.yaml`. The lab applies it once per engine
with `envsubst`, which fills in the engine name, the prefill time per token
and the KV transfer time. Two engines come up first: `sim-short` and
`sim-mix`. The three P/D engines, `sim-p`, `sim-d25` and `sim-d5`, come in
Part 6.

The engine arguments set the latency model and the KV cache. The flags are
documented in the simulator's
[configuration reference][x-cfg] and its [latency simulation page][x-lat].
The KV cache needs `POD_IP`, so the Deployment reads it from the downward API.
Without it, the simulator exits at start-up. The container runs as UID 65532
with the baseline fields, a read-only root filesystem, a `tmp` emptyDir and a
memory limit of 128Mi. The probe is the simulator's `/health/ready`. The
ServiceAccount does not mount a token.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: sim-short, namespace: p12-19-fleet}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: sim-short, namespace: p12-19-fleet}
spec:
  replicas: 1
  selector: {matchLabels: {app: sim, sim: sim-short}}
  template:
    metadata: {labels: {app: sim, sim: sim-short}}
    spec:
      serviceAccountName: sim-short
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: engine
          image: ghcr.io/llm-d/llm-d-inference-sim:v1.1.0@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617
          args: [--model=chat-sim, --port=8000, --max-num-seqs=4, --max-model-len=4096, --latency-calculator=per-token, --prefill-overhead=30ms, --prefill-time-per-token=2ms, --inter-token-latency=25ms, --time-factor-under-load=1.5, --kv-cache-transfer-time-per-token=0s, --enable-kvcache, --kv-cache-size=2048, --block-size=16]
          env: [{name: POD_IP, valueFrom: {fieldRef: {fieldPath: status.podIP}}}]
          ports: [{containerPort: 8000, name: http}]
          readinessProbe: {httpGet: {path: /health/ready, port: 8000}, periodSeconds: 2}
          resources: {requests: {cpu: 100m, memory: 64Mi}, limits: {memory: 128Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: sim-short, namespace: p12-19-fleet}
spec: {selector: {app: sim, sim: sim-short}, ports: [{port: 8000, name: http}]}
```

The block is `sim.yaml` for `sim-short`, as `envsubst` fills it in. In the
script the file holds `${NAME}`, `${PREFILL}`, `${XFER}` and `${SIM_IMAGE}` in
those places, so one file serves every engine.

Prometheus scrapes the engines every 1 s, so a 30 s window holds enough
samples for a histogram quantile. Its config is a ConfigMap, and its
Deployment carries the same baseline, with UID 65534 and a `data` emptyDir:

```yaml
global: {scrape_interval: 1s, evaluation_interval: 1s}
scrape_configs:
  - job_name: sim-short
    static_configs: [{targets: ["sim-short:8000"]}]
  - job_name: sim-mix
    static_configs: [{targets: ["sim-mix:8000"]}]
  - job_name: sim-d25
    static_configs: [{targets: ["sim-d25:8000"]}]
```

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: prom, namespace: p12-19-fleet}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: prom, namespace: p12-19-fleet}
spec:
  replicas: 1
  selector: {matchLabels: {app: prom}}
  template:
    metadata: {labels: {app: prom}}
    spec:
      serviceAccountName: prom
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, fsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: prometheus
          image: quay.io/prometheus/prometheus:v3.17.0@sha256:6f3b8b7ead4fb2d146b89503b5d244ee51dfa58316badee0fabbbca78c141438
          args: ["--config.file=/etc/prometheus/prometheus.yml", "--storage.tsdb.path=/data", "--storage.tsdb.retention.time=1h"]
          ports: [{containerPort: 9090}]
          readinessProbe: {httpGet: {path: /-/ready, port: 9090}, periodSeconds: 2}
          resources: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 256Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          volumeMounts: [{name: config, mountPath: /etc/prometheus, readOnly: true}, {name: data, mountPath: /data}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: config, configMap: {name: prom-config}}, {name: data, emptyDir: {}}, {name: tmp, emptyDir: {}}]
```

The block is `prom.yaml` as `envsubst` fills it in. In the script the image is
`${PROM_IMAGE}`, so the Prometheus and intruder Pods use the same pinned image.

```bash
kubectl -n "$NS" create configmap prom-config --from-file=prometheus.yml
kubectl -n "$NS" create configmap k6-script --from-file=load.js
for n in sim-short sim-mix; do NAME=$n PREFILL=2ms XFER=0s envsubst '$NAME $PREFILL $XFER $SIM_IMAGE' <sim.yaml | kubectl apply -f - | grep deployment; done
envsubst '$PROM_IMAGE' <prom.yaml | kubectl apply -f - | grep deployment
for d in sim-short sim-mix prom; do kubectl -n "$NS" rollout status deploy/$d --timeout=240s; done
```

<!-- gate: output -->
```
configmap/prom-config created
configmap/k6-script created
deployment.apps/sim-short created
deployment.apps/sim-mix created
deployment.apps/prom created
Waiting for deployment "sim-short" rollout to finish: 0 of 1 updated replicas are available...
deployment "sim-short" successfully rolled out
deployment "sim-mix" successfully rolled out
Waiting for deployment "prom" rollout to finish: 0 of 1 updated replicas are available...
deployment "prom" successfully rolled out

check: the engines and Prometheus are ready: ok
```

The last check reads the args the engine was started with. The args line is
the proof of what the engine was told.

```bash
kubectl -n "$NS" get deploy sim-mix -o jsonpath='{.spec.template.spec.containers[0].args}' | jq -c .
```

<!-- gate: output -->
```
["--model=chat-sim","--port=8000","--max-num-seqs=4","--max-model-len=4096","--latency-calculator=per-token","--prefill-overhead=30ms","--prefill-time-per-token=2ms","--inter-token-latency=25ms","--time-factor-under-load=1.5","--kv-cache-transfer-time-per-token=0s","--enable-kvcache","--kv-cache-size=2048","--block-size=16"]
```

The `per-token` calculator adds a prefill cost that grows with the prompt: the
prefill part is `--prefill-overhead` plus the prompt length times
`--prefill-time-per-token`. Decode is `--inter-token-latency` for each output
token after the first. `--time-factor-under-load` scales the GPU-bound parts
when the engine is busy. The KV transfer time is zero here, because these
engines do not hand off to another engine.

Step 2 then shows the NetworkPolicy control working. The lab starts a Pod
labelled `app=intruder`, which no allow rule names. It is restricted like the
rest and uses the Prometheus image only for its `wget`. The Pod asks
`sim-short` for `/health/ready` with a 5 s timeout. The same request from the
Prometheus Pod, which the rules do name, goes right after it. The first
request is the deliberate failure of this step, and it must get no answer. The
default-deny egress policy and the engine's ingress rule both stop it, so the
result shows port-level reach only. The block is `intruder.yaml` as `envsubst`
fills it in, with the same pinned image as `prom.yaml`.

```yaml
apiVersion: v1
kind: Pod
metadata: {name: intruder, namespace: p12-19-fleet, labels: {app: intruder}}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: intruder
      image: quay.io/prometheus/prometheus:v3.17.0@sha256:6f3b8b7ead4fb2d146b89503b5d244ee51dfa58316badee0fabbbca78c141438
      command: ["sh", "-c", "if wget -q -T 5 -O /dev/null http://sim-short:8000/health/ready; then echo 'reached sim-short:8000'; else echo 'no answer from sim-short:8000 in 5 s'; fi"]
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
```

```bash
echo "a Pod labelled app=intruder, which no allow rule names (deliberate: this request must get no answer):"
envsubst '$PROM_IMAGE' <intruder.yaml | kubectl apply -f -
kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Succeeded pod/intruder --timeout=90s
kubectl -n "$NS" logs intruder
echo "the Prometheus Pod, labelled app=prom, which clients-to-engines and engines-from-clients name:"
kubectl -n "$NS" exec deploy/prom -- sh -c "if wget -q -T 5 -O /dev/null http://sim-short:8000/health/ready; then echo 'reached sim-short:8000'; else echo 'no answer from sim-short:8000 in 5 s'; fi"
```

<!-- gate: output -->
```text
a Pod labelled app=intruder, which no allow rule names (deliberate: this request must get no answer):
pod/intruder created
pod/intruder condition met
wget: download timed out
no answer from sim-short:8000 in 5 s
the Prometheus Pod, labelled app=prom, which clients-to-engines and engines-from-clients name:
reached sim-short:8000

check: a Pod without the allowed labels gets no answer from an engine: ok
check: the Prometheus Pod reaches the same engine: ok
```

The `wget: download timed out` line is the denied request: the default-deny
policy drops it, and the Pod hears nothing. The Prometheus Pod's request is
answered. The only difference between the two Pods is the `app` label that the
allow rules select on. The lab deletes the `intruder` Pod right after. The
policies enforced here are kindnet's, the default network plugin of a kind
cluster. [02.06](../02-networking/06-network-policies.md) teaches how
NetworkPolicy is enforced.

Step 3 defines the traffic mix. The k6 script, `load.js`, holds the mix in
`CLASSES`. Each class sets a share of requests, a range of input words and a
range of output tokens. The `short` mix sends every request from the chat
class. The `mix` sends 75 percent chat requests, 22 percent RAG requests with
400 to 1,200 input words, and 3 percent long requests with 2,500 to 3,500
input words. A seeded generator draws the lengths, so a rerun draws the same
requests.

```bash
sed -n '/^const CLASSES/,/^}\[__ENV/p' load.js
```

<!-- gate: output -->
```
const CLASSES = {
  short: [{ p: 1.0, inn: [20, 100], out: [16, 64] }],
  mix: [{ p: 0.75, inn: [20, 100], out: [16, 64] },
        { p: 0.22, inn: [400, 1200], out: [64, 192] },
        { p: 0.03, inn: [2500, 3500], out: [32, 128] }],
}[__ENV.MIXNAME || 'short'];
```

The step then checks that prefill follows prompt length. The helper `ask`
sends one request to `sim-short` at each of four prompt sizes, through
`kubectl exec` in the Prometheus Pod (the only Pod the policies let reach the
engine), and prints the elapsed time. The simulator counts word runs as
tokens, as the [tokenization page][x-tok] describes.

```bash
ask() { # ask ENGINE WORDS: one request, the prompt words and the answer's time
  local body s e
  body=$(jq -nc --argjson n "$2" '{model:"chat-sim",max_tokens:1,min_tokens:1,messages:[{role:"user",content:("t" + (now|tostring) + " " + ([range(0;$n)|"w\(.)"]|join(" ")))}]}')
  s=$(date +%s%N)
  kubectl -n "$NS" exec -i deploy/prom -- wget -qO- --header 'Content-Type: application/json' --post-data "$body" "http://$1:8000/v1/chat/completions" >/dev/null 2>&1
  e=$(date +%s%N)
  echo "$2 words: $(( (e - s) / 1000000 )) ms"
}
for n in 10 100 1000 3000; do ask sim-short $n; done
echo "configured: 30 ms + 2 ms per prompt token, and one output token adds no decode time"
```

<!-- gate: output -->
```
10 words: 286 ms
100 words: 436 ms
1000 words: 2269 ms
3000 words: 6266 ms
configured: 30 ms + 2 ms per prompt token, and one output token adds no decode time
```

The timings go through `kubectl exec`, so each one carries the exec overhead,
a few hundred milliseconds that the engine does not spend. The slope is the
number to read. From 1,000 to 3,000 words the time rises by
3,997 ms, which is about 2 ms a word (2.00 derived). That is the value
configured with `--prefill-time-per-token=2ms`.

### Part 2: the sweeps side by side

Step 4 sweeps both engines at once. Each point runs a closed load test with
1, 2, 4 and 8 k6 users for 50 s. The `short` and `mix` Jobs run at the same
time, so the two engines see the same clock. The script reads the engines' own
histograms over a 30 s window that ends 45 s after the second Job starts.
These are the three queries per point, with `{q}` standing for the engine's
`job` label:

```text
requests per second:  sum(increase(vllm:request_success_total{q}[30s])) / 30
TTFT p95:             histogram_quantile(0.95, sum by (le) (increase(vllm:time_to_first_token_seconds_bucket{q}[30s])))
output tokens/s:      increase(vllm:generation_tokens_total{q}[30s]) / 30
```

Each k6 Job is a restricted Pod. It runs as UID 12345, with no ServiceAccount
token, a read-only root filesystem, a `tmp` emptyDir and a memory limit of
512Mi. The `clients-to-engines` NetworkPolicy from step 1 is what lets it
reach the engines. This is `k6-job.yaml`, as `envsubst` fills it in for the
first run of the short-mix sweep, `s1`. In the script the file holds `${RUN}`,
`${MODE}`, `${MIXNAME}`, `${VUS}`, `${DURATION}`, `${TARGET}`, `${TARGET_P}`,
`${TARGET_D1}`, `${TARGET_D2}` and `${K6_IMAGE}` in those places:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: k6, namespace: p12-19-fleet}
automountServiceAccountToken: false
---
apiVersion: batch/v1
kind: Job
metadata: {name: k6-s1, namespace: p12-19-fleet}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 400
  template:
    metadata: {labels: {app: k6}}
    spec:
      restartPolicy: Never
      serviceAccountName: k6
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 12345, runAsGroup: 12345, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: k6
          image: grafana/k6:2.4.0@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276
          args: ["run", "--quiet", "/scripts/load.js"]
          env:
            - {name: MODE, value: "closed"}
            - {name: MIXNAME, value: "short"}
            - {name: VUS, value: "1"}
            - {name: DURATION, value: "50s"}
            - {name: TARGET, value: "sim-short"}
            - {name: TARGET_P, value: "x"}
            - {name: TARGET_D1, value: "x"}
            - {name: TARGET_D2, value: "x"}
            - {name: RUN, value: "s1"}
            - {name: K6_NO_USAGE_REPORT, value: "true"}
            - {name: HOME, value: /tmp}
          resources: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 512Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          volumeMounts: [{name: scripts, mountPath: /scripts, readOnly: true}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: scripts, configMap: {name: k6-script}}, {name: tmp, emptyDir: {}}]
```

The helpers `k6start`, `k6finish` and `sweep_point` are shell functions
defined in the lab script, so the commands in this chapter that call them run
only inside it. `sweep_point` starts the two Jobs, waits, queries
Prometheus and prints the k6 line of each. The k6 line shows completed
requests and the failure count:

```bash
for c in 1 2 4 8; do sweep_point $c; done
```

<!-- gate: output -->
```
c=1: LOAD mix=short vus=1 completed=45 failed=0 | LOAD mix=mix vus=1 completed=27 failed=0
c=2: LOAD mix=short vus=2 completed=77 failed=0 | LOAD mix=mix vus=2 completed=46 failed=0
c=4: LOAD mix=short vus=4 completed=116 failed=0 | LOAD mix=mix vus=4 completed=65 failed=0
c=8: LOAD mix=short vus=8 completed=119 failed=0 | LOAD mix=mix vus=8 completed=70 failed=0
```

Step 5 puts the two sweeps side by side. Each row is one user count. The
columns are requests per second, the 95th percentile of time to first token
and output tokens per second, for each mix.

```bash
paste sweep-short.tsv sweep-mix.tsv | awk -F'\t' 'NR==1{printf "%4s | %9s %11s %9s | %9s %11s %9s\n","users","short r/s","short TTFT95","short tok/s","mix r/s","mix TTFT95","mix tok/s"; next}
  {printf "%4d | %9.3f %9.2f s %9.1f | %9.3f %9.2f s %9.1f\n",$1,$2,$3,$4,$9,$10,$11}'
```

<!-- gate: output -->
```
users | short r/s short TTFT95 short tok/s |   mix r/s  mix TTFT95 mix tok/s
   1 |     0.966      0.24 s      35.3 |     0.483      2.12 s      33.7
   2 |     1.552      0.42 s      58.6 |     0.793      2.46 s      45.9
   4 |     2.276      0.47 s      93.1 |     1.241      4.19 s      78.6
   8 |     2.345      3.62 s      94.3 |     1.069      8.50 s      77.0

check: no sweep row is empty: ok
```

Read the `short` columns first. Requests per second rise from 2.276 at 4 users
to 2.345 at 8 users, but the 95th percentile of time to first token jumps
from 0.47 s to 3.62 s. More users add queue time, not throughput. The `mix`
columns show the same effect harder: throughput falls from 1.241 to 1.069
requests per second while the 95th percentile climbs to 8.50 s.
The knee is at 4 users for both, so the knee rule does not tell them apart.
The TTFT at that load does: 0.47 s against 4.19 s. A capacity plan that uses
the short sweep for a mixed workload will be too optimistic.

### Part 3: the capacity script and its tests

The planning script is [fleet.py][x-fleet], 176 lines, and its tests are
[test_fleet.py][x-test], 102 lines. Both use the Python standard library
only, and the script imports [serving_calc.py][x-calc] from 12.17.
The script has no defaults: every number a run uses is an argument, so each
result shows its inputs.

The lab copies those two files and `serving_calc.py` into a directory named
`cap` and runs them in the `python:3.12-slim` image, pinned by the index
digest in the header above. The run uses this command, held in `$PYRUN`:

```bash
PYRUN="docker run --rm --network none --read-only --tmpfs /tmp:rw,noexec,size=16m --cap-drop ALL --security-opt no-new-privileges --pids-limit 64 --memory 128m --user $(id -u):$(id -g) -e PYTHONDONTWRITEBYTECODE=1 -e PYTHONPATH=/cap -v $work/cap:/cap:ro -w /cap $PY_IMAGE"
```

Under those flags the container has no network, no capabilities and no
writable path except a 16 MiB `/tmp`, and the files are mounted read-only.
That is the baseline applied to a tool, so a bug or a bad input cannot reach
anything. It does not stop a wrong number: that control is the lack of
defaults and the dated source behind each argument. The container also runs
as the invoking user, not root. `PYRUN` stands for that command below. Plain
`python` in a directory with the same files runs the same commands.

The function that sets GPUs per replica is `gpus_per_replica`. It tries each
valid tensor-parallel degree up to 64, in order, and returns the first whose
share of weights plus KV cache fits in the usable memory:

```python
def gpus_per_replica(params, bytes_per_param, kv_bytes_per_token, attention_heads,
                     kv_heads, tokens_in_flight, gpu_gib, usable, limit=64):
    """The rule: the smallest tensor-parallel degree that serving_calc accepts for
    the model (it divides the attention heads, and it divides the KV heads or is
    a multiple of them) and keeps weights plus KV cache per GPU within usable x
    GPU memory. Degrees up to `limit` are tried. A degree above the KV heads
    replicates each KV head, so the per-GPU figure here is then optimistic for
    the cache (12.17)."""
    total = params * bytes_per_param + kv_bytes_per_token * tokens_in_flight
    for tp in serving_calc.tensor_parallel_choices(attention_heads, kv_heads, limit):
        if total / tp <= usable * gpu_gib * GIB:
            return tp, total / tp / GIB
    return None, None
```

The rule is the one stated under "GPUs per replica" above.

The 24 tests cover cost, headroom, the rule and the sweep. Three of them tie
the script to earlier chapters. `test_cache_room_matches_12_13_table` checks
the 138,839 cache tokens from [12.13][c13]. `test_matches_06_06` checks the 5
and 6 nodes from [06.06][c06-06]. `test_matches_12_08` checks the 0.0888 USD
per million tokens from [12.08][c12-08].

```bash
wc -l cap/fleet.py cap/test_fleet.py cap/serving_calc.py
$PYRUN python -m unittest -v test_fleet 2>&1 | tail -n 32
```

<!-- gate: output -->
```text
  176 cap/fleet.py
  102 cap/test_fleet.py
  265 cap/serving_calc.py
  543 total
# ...

----------------------------------------------------------------------
Ran 24 tests in 0.005s

OK

check: the capacity script's tests pass: ok
```

The three GPU runs use the 7B model from 12.13 (7,615,616,512 parameters at
2 bytes, 57,344 KV bytes per token) and Qwen2.5-32B-Instruct (262,144 KV
bytes per token, derived from 64 layers, 8 KV heads, head size 128 and BF16).
The models have 28 and 40 attention heads. The model facts come from the model
cards' `config.json`.

```bash
echo "7B, 64 sequences of 2,048 tokens, 80 GiB GPUs:"; $PYRUN python fleet.py gpus --params 7615616512 --bytes-per-param 2 --kv-bytes-per-token 57344 --attention-heads 28 --kv-heads 4 --tokens-in-flight 131072 --gpu-gib 80 --usable 0.9
echo "32B, 64 sequences of 4,096 tokens, 80 GiB GPUs:"; $PYRUN python fleet.py gpus --params 32763876352 --bytes-per-param 2 --kv-bytes-per-token 262144 --attention-heads 40 --kv-heads 8 --tokens-in-flight 262144 --gpu-gib 80 --usable 0.9
echo "32B, 32 sequences of 32,768 tokens, 80 GiB GPUs:"; $PYRUN python fleet.py gpus --params 32763876352 --bytes-per-param 2 --kv-bytes-per-token 262144 --attention-heads 40 --kv-heads 8 --tokens-in-flight 1048576 --gpu-gib 80 --usable 0.9
```

<!-- gate: output -->
```text
7B, 64 sequences of 2,048 tokens, 80 GiB GPUs:
tensor-parallel 1: 21.2 GiB per GPU of 72.0 usable; the cache has room for 1,082,558 tokens against 131,072 asked
32B, 64 sequences of 4,096 tokens, 80 GiB GPUs:
tensor-parallel 2: 62.5 GiB per GPU of 72.0 usable; the cache has room for 339,855 tokens against 262,144 asked
32B, 32 sequences of 32,768 tokens, 80 GiB GPUs:
tensor-parallel 8: 39.6 GiB per GPU of 72.0 usable; the cache has room for 2,109,327 tokens against 1,048,576 asked
```

The 7B model fits on one GPU. The 32B model at 262,144 tokens needs
tensor-parallel 2, with room for 339,855 tokens. At 1,048,576 tokens, degrees
1, 2 and 4 do not fit in 72 GiB, so the rule settles on 8, with room for
2,109,327 tokens.

### Part 4: replicas, N+1, zones and regions

Step 7 turns each sweep into a planning point: the highest load at or below
the knee where TTFT p95 meets the SLO. The lab sets `SLO=2.5`. It then reads
three values from the mix's output line for later steps: `REPL` (16, the
replica count), `PLAN_TTFT` (2.46) and `FACTOR` (0.64, the SLO factor).

```bash
echo "SLO: TTFT p95 at most $SLO s. Forecast peak: 12 requests per second."
echo "short prompts only:"; $PYRUN python fleet.py plan --sweep sweep-short.tsv --slo-ttft-s $SLO --peak-rps 12
echo "the mix:";            $PYRUN python fleet.py plan --sweep sweep-mix.tsv --slo-ttft-s $SLO --peak-rps 12
echo "an SLO nothing meets (deliberate: the script must refuse):"; $PYRUN python fleet.py plan --sweep sweep-mix.tsv --slo-ttft-s 0.1 --peak-rps 12
```

<!-- gate: output -->
```text
SLO: TTFT p95 at most 2.5 s. Forecast peak: 12 requests per second.
short prompts only:
knee at 4 users; planning point 4 users, 2.276 requests/s, TTFT p95 0.47 s (SLO 2.5 s); SLO factor 0.97; replicas for 12.0 requests/s: 6
the mix:
knee at 4 users; planning point 2 users, 0.793 requests/s, TTFT p95 2.46 s (SLO 2.5 s); SLO factor 0.64; replicas for 12.0 requests/s: 16
an SLO nothing meets (deliberate: the script must refuse):
knee at 4 users; no point at or below it meets TTFT p95 <= 0.1 s: refuse to plan

check: the mix has a planning point: ok
check: the script refuses an SLO nothing meets: ok
```

The short-prompt sweep plans 6 replicas for 12 requests per second, and the
mix plans 16. The third run is the deliberate failure of this part: no point
meets an SLO of 0.1 s, so the script prints `refuse to plan`.

Next, the 16 single-GPU replicas and the 9 whole-node replicas become nodes
and zones:

```bash
echo "$REPL replicas of the 7B model (1 GPU each, 8 per node), 3 zones:"; $PYRUN python fleet.py zones --replicas $REPL --gpus-per-replica 1 --gpus-per-node 8 --zones 3
echo "9 replicas of the 32B model at 32,768 tokens (8 GPUs each, a whole node), 3 zones:"; $PYRUN python fleet.py zones --replicas 9 --gpus-per-replica 8 --gpus-per-node 8 --zones 3
```

<!-- gate: output -->
```text
16 replicas of the 7B model (1 GPU each, 8 per node), 3 zones:
16 replicas, 8 per node: 2 nodes; N+1 3 nodes (24 GPUs); zone loss over 3 zones 3 nodes (24 GPUs)
9 replicas of the 32B model at 32,768 tokens (8 GPUs each, a whole node), 3 zones:
9 replicas, 1 per node: 9 nodes; N+1 10 nodes (80 GPUs); zone loss over 3 zones 15 nodes (120 GPUs)
```

The 16 single-GPU replicas fit on 2 nodes, and 3 nodes cover both N+1 and a
zone loss. The 9 whole-node replicas need 9 nodes, 10 with N+1, and 15 nodes
(120 GPUs) for a zone loss.

Step 8 then sets headroom per region, after the prices. The 71 ms is the P50
from East US to West US 2 on [Azure's latency page][azure], updated
2026-08-20. Every price in the step is a cited input, dated 2026-12-16 in the
script's comments, with the page it came from. The first awk line turns
Azure VM prices over 8 GPUs, and reservation prices over their term hours
(8,760 or 26,280), into per-GPU-hour prices:

```bash
echo "per GPU-hour, Azure westus, from the VM prices over 8 GPUs and the reservations over their term hours:"
awk 'BEGIN{printf "  H100 on demand %.3f  spot %.3f  1-year reserved %.3f  3-year reserved %.3f\n  H200 on demand %.3f\n", 127.816/8, 23.620397/8, 716588/8760/8, 1474603/26280/8, 110.24/8}'
echo "regions, a peak of 12 replicas, the mix's planning-point TTFT p95 of $PLAN_TTFT s, East US to West US 2:"
for r in 2 3 4; do $PYRUN python fleet.py regions --peak-replicas 12 --regions $r --ttft-s $PLAN_TTFT --rtt-ms 71; done
```

<!-- gate: output -->
```text
per GPU-hour, Azure westus, from the VM prices over 8 GPUs and the reservations over their term hours:
  H100 on demand 15.977  spot 2.953  1-year reserved 10.225  3-year reserved 7.014
  H200 on demand 13.780
regions, a peak of 12 replicas, the mix's planning-point TTFT p95 of 2.46 s, East US to West US 2:
2 regions: 12 replicas each, 24 in all for a peak of 12; normal load 50% of capacity; failed over, TTFT p95 2.46 s + 0.071 s round trip = 2.531 s
3 regions: 6 replicas each, 18 in all for a peak of 12; normal load 67% of capacity; failed over, TTFT p95 2.46 s + 0.071 s round trip = 2.531 s
4 regions: 4 replicas each, 16 in all for a peak of 12; normal load 75% of capacity; failed over, TTFT p95 2.46 s + 0.071 s round trip = 2.531 s
```

After a failover, the script adds 0.071 s to the interpolated 2.46 s and
prints 2.531 s. The p95 is known only to be at most 2.5 s, so the 0.031 s
overshoot is spurious precision: a failover can exceed the SLO, and a finer
bucket near 2.5 s is needed to say by how much. The script reports the figure
and does not change the plan.

### Part 5: cost, reserved, spot and API

Everything in this part is arithmetic over cited inputs. None of the prices,
throughputs or latencies is measured here. The cited inputs are comments in
the lab script, each with its source and date. The cost runs convert the
prices into SLO-met tokens. Each uses the Llama 3.1 8B FP8 throughput from the
cited NVIDIA page, the 0.64 SLO factor and one GPU:

```bash
echo "SLO factor from the mix sweep: $FACTOR"
echo "SLO-met tokens per dollar across classes (Llama 3.1 8B FP8 throughput, the cited page):"
echo -n "  Azure H100 on demand: "; $PYRUN python fleet.py cost --usd-per-gpu-hour $H100_OD --gpus 1 --tok-s 14991.62 --slo-factor $FACTOR
echo -n "  Azure H200 on demand: "; $PYRUN python fleet.py cost --usd-per-gpu-hour $H200_OD --gpus 1 --tok-s 17162.49 --slo-factor $FACTOR
echo -n "  Lambda H100 SXM:      "; $PYRUN python fleet.py cost --usd-per-gpu-hour 4.89 --gpus 1 --tok-s 14991.62 --slo-factor $FACTOR
echo -n "  Lambda GH200:         "; $PYRUN python fleet.py cost --usd-per-gpu-hour 2.59 --gpus 1 --tok-s 16352.99 --slo-factor $FACTOR
```

<!-- gate: output -->
```text
SLO factor from the mix sweep: 0.64
SLO-met tokens per dollar across classes (Llama 3.1 8B FP8 throughput, the cited page):
  Azure H100 on demand: 15.977 USD x 1 GPU, 14,991.62 tok/s x SLO factor 0.64: 0.4626 USD per million SLO-met tokens
  Azure H200 on demand: 13.78 USD x 1 GPU, 17,162.49 tok/s x SLO factor 0.64: 0.3485 USD per million SLO-met tokens
  Lambda H100 SXM:      4.89 USD x 1 GPU, 14,991.62 tok/s x SLO factor 0.64: 0.1416 USD per million SLO-met tokens
  Lambda GH200:         2.59 USD x 1 GPU, 16,352.99 tok/s x SLO factor 0.64: 0.0687 USD per million SLO-met tokens
```

The reserve runs price a day as a reserved base plus on-demand burst. The
first day is 20 hours at 2 replicas and 4 hours at 6. The second is 2 hours at
4 replicas and 22 hours at 0:

```bash
echo "a day of 20 h at 2 replicas and 4 h at 6, Azure H100, 1 GPU each:"
$PYRUN python fleet.py reserve --profile 20:2,4:6 --gpus-per-replica 1 --on-demand $H100_OD --reserved $H100_1Y
echo "a day of 2 h at 4 replicas (a short peak only):"
$PYRUN python fleet.py reserve --profile 2:4,22:0 --gpus-per-replica 1 --on-demand $H100_OD --reserved $H100_1Y
```

<!-- gate: output -->
```text
a day of 20 h at 2 replicas and 4 h at 6, Azure H100, 1 GPU each:
break-even 64.0% of the day; reserve 2 replicas; per day on-demand only 1,023, all reserved for the peak 1,472, reserved base + on-demand burst 746 USD
a day of 2 h at 4 replicas (a short peak only):
break-even 64.0% of the day; reserve 0 replicas; per day on-demand only 128, all reserved for the peak 982, reserved base + on-demand burst 128 USD
```

The spot runs compare spot at 2.953 USD with on-demand at 15.977. Each
interruption loses a restart plus a redo. The first run uses 25.33 s for the
restart (the 12.14 stand-in) and 30 s to redo. The second uses 300 s for the
restart, an input and not a measurement. The last run sets self-hosting
against an API. The mix averages about 311 prompt and 61 output tokens a
request, and one Lambda H100 serves 14,991.62 output tokens per second:

```bash
echo "spot, H100 westus; a restart of 25.33 s (12.14's stand-in), then a slow real load of 300 s (an input, not a measurement):"
$PYRUN python fleet.py spot --on-demand $H100_OD --spot $H100_SPOT --restart-s 25.33 --redo-s 30
$PYRUN python fleet.py spot --on-demand $H100_OD --spot $H100_SPOT --restart-s 300 --redo-s 30
echo "build against API: the mix averages about 311 prompt and 61 output tokens a request; one Lambda H100 at 14,991.62 output tokens per second:"
$PYRUN python fleet.py api --gpu-usd-per-hour 4.89 --tok-s 14991.62 --in-tokens 311 --out-tokens 61 --api-in 0.10 --api-out 0.50
```

<!-- gate: output -->
```text
spot, H100 westus; a restart of 25.33 s (12.14's stand-in), then a slow real load of 300 s (an input, not a measurement):
restart 25.33 s + redo 30 s = 55.33 s lost per interruption; spot 2.953 breaks even with on-demand 15.977 at 287.0 interruptions per hour; at 1 per hour spot costs 2.998 USD per GPU-hour
restart 300 s + redo 30 s = 330 s lost per interruption; spot 2.953 breaks even with on-demand 15.977 at 48.1 interruptions per hour; at 1 per hour spot costs 3.223 USD per GPU-hour
build against API: the mix averages about 311 prompt and 61 output tokens a request; one Lambda H100 at 14,991.62 output tokens per second:
self-hosting breaks even with the API at 9.0% utilisation of one GPU
```

The spot break-evens are arithmetic and not operating points, as the cost
section explains.

A reader replaces every input with their own figure: current prices, a sweep
on their own engine, measured restart and redo times, their own day's
traffic, their own token averages and their own SLO factor. The output
changes with each input, so these numbers are one worked case.

### Part 6: prefill and decode apart

This part is a latency model. Each engine is a simulator with a fixed prefill
time and a fixed transfer time per token. There is no routing sidecar, no
queueing and no prefill and decode interference, so the numbers are what the
model predicts, not what a serving stack does under load.

The first two runs give the KV transfer time per prompt token on 25 Gbit/s and
5 Gbit/s links at 80 percent efficiency. The third gives the KV size of a
3,000-token prompt:

```bash
$PYRUN python fleet.py pd --kv-bytes-per-token 57344 --gbit 25 --efficiency 0.8 --prefill-tok-s 10000
$PYRUN python fleet.py pd --kv-bytes-per-token 57344 --gbit 5 --efficiency 0.8 --prefill-tok-s 10000
awk 'BEGIN{printf "a 3,000-token prompt moves %.0f MiB of KV cache\n", 3000*57344/1048576}'
```

<!-- gate: output -->
```text
25 Gbit/s at 80%: 22938 ns per prompt token; 23% of a prefill running at 10,000 tokens/s
5 Gbit/s at 80%: 114688 ns per prompt token; 115% of a prefill running at 10,000 tokens/s
a 3,000-token prompt moves 164 MiB of KV cache
```

The prefill engine `sim-p` takes 100 us per prefill token and no transfer. The
decode engines `sim-d25` and `sim-d5` take the transfer time of their link
from the per-token figures above, which the script holds in `X25` and `X5`.
All three come from the `sim.yaml` template shown in step 2:

```bash
NAME=sim-p PREFILL=100us XFER=0s envsubst '$NAME $PREFILL $XFER $SIM_IMAGE' <sim.yaml | kubectl apply -f - | grep deployment
NAME=sim-d25 PREFILL=100us XFER=${X25}ns envsubst '$NAME $PREFILL $XFER $SIM_IMAGE' <sim.yaml | kubectl apply -f - | grep deployment
NAME=sim-d5 PREFILL=100us XFER=${X5}ns envsubst '$NAME $PREFILL $XFER $SIM_IMAGE' <sim.yaml | kubectl apply -f - | grep deployment
for d in sim-p sim-d25 sim-d5; do kubectl -n "$NS" rollout status deploy/$d --timeout=240s; done
```

<!-- gate: output -->
```text
deployment.apps/sim-p created
deployment.apps/sim-d25 created
deployment.apps/sim-d5 created
Waiting for deployment "sim-p" rollout to finish: 0 of 1 updated replicas are available...
deployment "sim-p" successfully rolled out
Waiting for deployment "sim-d25" rollout to finish: 0 of 1 updated replicas are available...
deployment "sim-d25" successfully rolled out
deployment "sim-d5" successfully rolled out
```

The k6 `pd` mode plays the routing sidecar. For three prompt lengths of 100,
1,000 and 3,000 tokens it sends three requests each: one hop to `sim-p`, then
one to each decode engine with the transfer parameters `sim-p` returned. It
logs nine lines, and every line returns 200 on all three hops:

```bash
k6start pd pd 1 280s x short sim-p sim-d25 sim-d5
k6finish pd
sed -n 's/.*msg="\(PD [^"]*\)".*/\1/p' pd.log
```

<!-- gate: output -->
```text
PD n=100 prefill_ms=43 fast_ms=5 slow_ms=14 codes=200/200/200
PD n=100 prefill_ms=42 fast_ms=4 slow_ms=14 codes=200/200/200
PD n=100 prefill_ms=42 fast_ms=4 slow_ms=14 codes=200/200/200
PD n=1000 prefill_ms=135 fast_ms=25 slow_ms=119 codes=200/200/200
PD n=1000 prefill_ms=135 fast_ms=25 slow_ms=117 codes=200/200/200
PD n=1000 prefill_ms=133 fast_ms=26 slow_ms=117 codes=200/200/200
PD n=3000 prefill_ms=336 fast_ms=93 slow_ms=352 codes=200/200/200
PD n=3000 prefill_ms=336 fast_ms=75 slow_ms=349 codes=200/200/200
PD n=3000 prefill_ms=337 fast_ms=73 slow_ms=350 codes=200/200/200
```

The summary averages those lines by prompt length. The TTFT split is prefill,
then transfer:

```bash
awk '{n[$1]++; p[$1]+=$2; f[$1]+=$3; s[$1]+=$4}
  END{printf "%6s %12s %16s %16s %20s %20s\n","tokens","prefill ms","transfer 25G ms","transfer 5G ms","TTFT split 25G","TTFT split 5G";
      for (k in n) printf "%6d %12.0f %16.0f %16.0f %12.0f + %4.0f ms %12.0f + %4.0f ms\n",k,p[k]/n[k],f[k]/n[k],s[k]/n[k],p[k]/n[k],f[k]/n[k],p[k]/n[k],s[k]/n[k]}' pd.txt | sort -n
```

<!-- gate: output -->
```text
tokens   prefill ms  transfer 25G ms   transfer 5G ms       TTFT split 25G        TTFT split 5G
   100           42                4               14           42 +    4 ms           42 +   14 ms
  1000          134               25              118          134 +   25 ms          134 +  118 ms
  3000          336               80              350          336 +   80 ms          336 +  350 ms

check: every P/D request returned 200 on all three hops: ok
check: the 5 Gbit/s transfer takes more than 3 times as long as the 25 Gbit/s one at 3,000 tokens: ok
```

The transfer grows with the prompt, and at 3,000 tokens the 5 Gbit/s transfer
takes longer than the 336 ms prefill.

The decode engine's prompt tokens come from the transfer, not from its own
compute:

```bash
kubectl -n "$NS" exec deploy/prom -- wget -qO- http://sim-d25:8000/metrics | grep -E '^vllm:prompt_tokens_by_source_total'
```

<!-- gate: output -->
```text
vllm:prompt_tokens_by_source_total{model_name="chat-sim",source="external_kv_transfer"} 12354
vllm:prompt_tokens_by_source_total{model_name="chat-sim",source="local_cache_hit"} 0
vllm:prompt_tokens_by_source_total{model_name="chat-sim",source="local_compute"} 0

check: the decode engine counts prompt tokens by source external_kv_transfer: ok
```

The decode engine counts 12,354 prompt tokens as `external_kv_transfer`.

### The SGLang check, the footprint and cleanup

Step 10 reads the CPU model and checks for AMX, the matrix extension the
SGLang CPU backend needs:

```bash
echo "cpu: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | sed 's/^ //')"
echo "AMX flags: $(grep -o 'amx[a-z_0-9]*' /proc/cpuinfo | sort -u | tr '\n' ' ')"
if grep -q amx_tile /proc/cpuinfo 2>/dev/null; then echo "AMX present: the SGLang CPU step could run here"; else echo "no AMX: SGLang's CPU backend is not run"; fi
```

<!-- gate: output -->
```text
cpu: Intel(R) Core(TM) i3-7100U CPU @ 2.40GHz
AMX flags: 
no AMX: SGLang's CPU backend is not run
```

The lab host has no `amx_tile` flag, so the step prints the line above and
skips the backend. A GitHub-hosted runner reported no AMX either, so it prints
the same line there.

Step 11 runs with every workload still up. It lists the pods with their
requests and limits:

```bash
kubectl -n "$NS" get pods --field-selector=status.phase=Running -o custom-columns=NAME:.metadata.name,CPU_REQ:.spec.containers[0].resources.requests.cpu,MEM_REQ:.spec.containers[0].resources.requests.memory,MEM_LIMIT:.spec.containers[0].resources.limits.memory
```

<!-- gate: output -->
```text
NAME                         CPU_REQ   MEM_REQ   MEM_LIMIT
prom-575489447d-p5fxj        100m      128Mi     256Mi
sim-d25-66b64779c6-59l6q     100m      64Mi      128Mi
sim-d5-6bd77b764d-f52ch      100m      64Mi      128Mi
sim-mix-c5b47db44-lbqkr      100m      64Mi      128Mi
sim-p-5498959555-8m5vn       100m      64Mi      128Mi
sim-short-56c66d88c6-77wzd   100m      64Mi      128Mi
```

Next, the node's container memory and the memory pressure file. The memory
figures were sampled 45 seconds into each sweep point, with both k6 Jobs and
both engines busy, for the 1, 2, 4 and 8 user points:

```bash
echo "node container memory at 45 s into each sweep point (both k6 Jobs and both engines busy):$MEMS"
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "$NODE"
if [ -r /proc/pressure/memory ]; then cat /proc/pressure/memory; else echo 'no PSI on this host'; fi
```

<!-- gate: output -->
```text
node container memory at 45 s into each sweep point (both k6 Jobs and both engines busy): c=1:988.3MiB  c=2:1.079GiB  c=4:1.098GiB  c=8:1.108GiB 
NAME                      CPU %     MEM USAGE / LIMIT
lab-12-19-control-plane   14.80%    1.139GiB / 7.134GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=1578979967
full avg10=0.00 avg60=0.00 avg300=0.00 total=1112466470
```

At the end the node holds 1.139 GiB, with 14.80 percent CPU. The `some
avg10=0.00` line means no task waited for memory in the last ten seconds. The
host is shared, so the cumulative `total` figures are not this lab's.

Step 12 deletes the namespace and confirms it is gone:

```bash
kubectl delete ns "$NS" --wait=true --timeout=180s
kubectl get ns "$NS" 2>&1 | head -2
```

<!-- gate: output -->
```text
namespace "p12-19-fleet" deleted
Error from server (NotFound): namespaces "p12-19-fleet" not found
```

<!-- gate: output -->
```text
checks failed: 0
script run time: 397 s
```

The error on the second line is the expected answer to the check that the
namespace is gone. The last block is the script's own count of failed
checks.

## Cited, not run

Each item below is cited, not run in this lab, with its source and the reason.

- **SGLang CPU backend.** The [v1.0.0 CPU server guide][e14] targets Intel
  Xeon with AMX, and the [`v1.0.0-xeon` tag][e13] is the image. Not run: the
  lab host has no AMX, and a [runner reported][e15] AMD EPYC 7763 with no
  `amx_tile`.
- **Real loaders.** All vendor-reported. NVIDIA's [benchmark][x9] shows
  14.34 s against 47.99 s for Llama 3 8B on one A10G. [GKE][x10] says "up to
  six times faster". The [fastsafetensors paper][x11] reports 4.8x to 7.5x.
  The [Run:ai Model Streamer][x-rs], [fastsafetensors][x-fs] and
  [tensorizer][x-tz] pages describe the flags. Not run: they need a GPU and a
  model store.
- **Compile and CUDA-graph caches.** The [torch.compile design note][tc-design]
  and [envs.py][x13] cover the cache root. The page does not say CUDA graphs
  are saved to disk. Not run: no GPU engine was started.
- **KServe LocalModelCache and modelcar.** The [CRD at v0.21.0][x14], the
  [LocalModelCache docs][x15] and the [OCI docs][x16]. Not run: KServe was not
  installed.
- **GPU memory snapshots and checkpoint/restore.** [cuda-checkpoint][x17]
  needs driver 550 or later. Not run: there is no GPU.
- **TensorRT-LLM with Triton, Dynamo and Ray Serve.** Compared by interfaces
  and metric names only, from [trtllm-serve at v1.3.0][e5], [Triton metrics at
  v2.75.0][e6], the [TensorRT-LLM backend README][e-tb] (read on `main`, not
  matched to v1.3.0), [Dynamo CRDs at v1.7.1][e10], [Ray Serve on
  Kubernetes][e12] and [Ray Serve LLM observability][e-ray-obs]. Not run: none
  was deployed, and each needs GPUs.
- **Facets of the engine table that were not read.** Shutdown behaviour for
  SGLang, TensorRT-LLM, Triton and Ray Serve. Kubernetes packaging for
  TensorRT-LLM. KV usage for Dynamo. What the Dynamo planner does with the
  prefill and decode pools, and how its graph compares with llm-d. Not
  checked: the section made no claim about them, and each needs the upstream
  page at the tag.
- **`vllm bench serve`, guidellm and genai-perf.** The standard load tools for
  an engine, named and not run, as in [12.13][c13-cited]. The load here came
  from k6, which the guide already teaches.
- **Real KV transfer and offload.** NIXL, Mooncake, LMCache and the vLLM
  OffloadingConnector, their metrics under load, and any real P/D gain. The
  [NIXL connector][e20], [Mooncake connector][e21], [KV offloading][e19] and
  [LMCache][e24] pages are cited. Not run: the P/D step is a simulator with no
  real KV transfer, and it measures a latency model only.
- **GPU prices, throughput ratios and the API price.** Cited inputs, not
  measured: [Azure retail prices][x26], read 2026-12-16 for westus; [Lambda
  pricing][x27], read 2026-12-16 with no effective date; [NVIDIA's
  TensorRT-LLM performance overview][x28], vendor-reported, updated
  2025-09-15; and [Anthropic pricing][x29], read 2026-12-16.
- **Cross-region latency and a real region failover.** The [Azure latency
  page][azure], updated 2026-08-20, gives 71 ms P50 from East US to West US 2
  and 83 ms to West Europe. Not run: the lab has one cluster, so the 71 ms is
  added to the stand-in's TTFT by arithmetic. [13.03][mr13] and
  [14.11][mr14] own the active-active mechanics.
- **Karpenter, the Cluster Autoscaler and real GPU node provisioning.** These
  set the scale-up time of a real fleet. [12.14][c14] already lists them as
  not run, and this lab runs no node autoscaler, so the node counts in Part 4
  are arithmetic.

## How it works under the hood

A plan starts with a sweep. The lab drives a closed loop of 1 to 8 virtual
users at a simulated engine (llm-d-inference-sim v1.1.0) and records
requests per second, TTFT p95 and tokens per second at each step. The
simulator splits a request in two. Prefill costs `prefill-overhead +
(n - n_cached) x prefill-time-per-token`, and decode costs `(output tokens
- 1) x inter-token-latency`. `time-factor-under-load` scales the GPU-bound
parts when the pool is busy, not the KV transfer
([latency model][x-lat]).

The lab sets prefill to 30 ms plus 2 ms per prompt token. The one-request
check in step 3 shows the time growing with the prompt, with a slope of about
2 ms per word. Its absolute values carry the `kubectl exec` overhead, so the
slope is the figure that means something.

The knee is where the engine runs out of room. `max-num-seqs` caps how many
sequences decode together. Below the cap one more user adds throughput. Past
it, requests queue, throughput flattens and queue wait grows. The rate at the
knee is roughly `max-num-seqs` divided by the service time of an average
request: its prefill plus its decode, each scaled by
`time-factor-under-load`. For the mix that is 30 ms + 311 x 2 ms of prefill
and 60 x 25 ms of decode, 2.152 s, times 1.5, or 3.23 s. Then 4 / 3.23 = 1.24
requests per second, against the 1.241 recorded (derived from the average
lengths).

Little's law ties the sweep together: L = lambda x W. In a closed loop with
no think time, L is the user count, so W = users / requests per second. At 4
users on the short mix that is 4 / 2.276 = 1.76 s for the whole request,
decode included. The engine side of this is in
[12.13](13-operating-an-inference-engine.md).

TTFT at the knee is a different quantity. It is set by the prefill of the
long requests in the tail and by the queue wait before prefill starts.

### Why the knee moves with the mix

The short mix is all requests with 20 to 100 prompt tokens. The mix adds 22
percent with 400 to 1,200 and 3 percent with 2,500 to 3,500. Both knee at 4
users, but the knee's height falls from 2.276 to 1.241 requests per second,
and TTFT p95 at the knee rises from 0.47 s to 4.19 s, because the p95 sits in
the long tail. The mix is already at 2.46 s at 2 users, against a 2.5 s SLO,
so its planning point is 2 users at 0.793 requests per second. Planning from
the mix's knee would take a point whose TTFT p95 of 4.19 s misses the SLO.

### Why a ratio over a stand-in transfers and a rate does not

The simulator's latencies belong to no GPU. Thirty milliseconds plus 2 ms per
token is a setting, not a measurement of a card, so a requests-per-second
figure from the sweep is a number about the simulator. A ratio of two points
on the same sweep keeps the shape of the queue, and that shape transfers: how
soon throughput flattens and where the knee sits against the SLO. The SLO
factor is the planning rate over the best rate the sweep reached: 0.793 /
1.241 = 0.64 for the mix, and 2.276 / 2.345 = 0.97 for short prompts.

The SLO factor is the only stand-in number in the cost step. The price is
cited and dated, and the tokens per second is the cited TensorRT-LLM figure
for a real GPU. The cost step divides the GPU-hour price by the SLO-met tokens
that hour buys:

```text
USD per million SLO-met tokens
  = price per GPU-hour / (tokens per second x SLO factor x 3600) x 1,000,000
```

The prefill-to-decode KV transfer is a ratio too. Its size rests on one
assumption, a prefill of 10,000 tokens per second. The transfer is 23 percent
of that prefill at 25 Gbit/s and 115 percent at 5 Gbit/s. The simulator's
timings reproduce the shape, 22 and 105 percent at 3,000 tokens. Halve the
assumed prefill speed and both shares halve, so the link size that a real
engine needs depends on that engine's own prefill speed.

## Production notes

> **In production:** measure your own mix from request logs, or from the
> engine's `vllm:request_prompt_tokens` and `vllm:request_generation_tokens`
> histograms. The lab's classes are an assumption until you do.

> **In production:** re-run the sweep whenever the mix, the engine version or
> the model changes. The knee's rate fell from 2.276 to 1.241 requests per
> second when only the mix changed.

> **In production:** keep the failover latency budget separate from the SLO.
> The lab adds the 0.071 s East US to West US 2 round trip to the 2.46 s
> planning TTFT, which prints 2.531 s. The 2.46 s is interpolated inside a
> bucket, so treat the sum as a warning, not a measurement. A failover is a
> different budget from the 2.5 s SLO. Name the one it is measured against, and
> put a histogram bucket edge near it. Multi-region design
> is in [13.03][mr13] and [14.11][mr14].

> **In production:** whole-node replicas make spares and zone losses lumpy:
> nine 8-GPU replicas need 15 nodes (120 GPUs) to survive a zone loss. One
> replica can move the bill by a whole node.

> **In production:** commitments buy the floor, not the peak. The lab's
> reserved base with on-demand burst cost 746 USD a day, against 1,472 for
> reserving the peak. The break-even is 64.0 percent of the day.

> **In production:** spot suits batch with a measured restart. Take the
> restart from your own engine, not from the 25.33 s stand-in of
> [12.14](14-inference-autoscaling-and-cold-start.md).

> **In production:** prices and throughput pages are dated and they change.
> The Azure prices were read on 2026-12-16 for westus, and the Lambda page has
> no date. The script takes them as arguments for that reason. Re-read the
> pages and cite the date.

> **In production:** pin weight sources (a digest for an `oci://` modelcar, a
> checksum or object versioning for bucket weights, checked before serving),
> and give the loader its own
> least-privilege ServiceAccount. Nothing uses `default`. Its bucket credential
> needs read on the one prefix that holds the weights and nothing else. The
> GKE page cited above shows the Workload Identity binding for it ([GKE][x10]).

> **In production:** keep the KV transfer ports reachable only by the pools.
> vLLM lists KV cache transfer among the communications that are insecure by
> default, and `/metrics` is an open endpoint ([security guide][e1]). Write
> the NetworkPolicy around the ports of the connector you run, such as
> `VLLM_NIXL_SIDE_CHANNEL_PORT` for NIXL ([NIXL connector][e20]). `/metrics`
> shares the API port, so a NetworkPolicy can only limit which Pods reach the
> engine at all (the router or gateway and Prometheus). To hide `/metrics`
> from API clients, put a proxy or router in front that exposes only the API
> paths, or bind metrics to a separate listener if the engine offers one.

> **In production:** use `cache_salt` for tenants that share a prefix cache.
> vLLM hashes the salt into the first block, so a request reuses a cached
> prefix only when the salts match ([prefix caching][e-pc]). The gateway must
> set the salt from the authenticated tenant, never from client input, and the
> salt must not be guessable.

## Quick Reference

The commands are the lab's own. `$PYRUN` is the interpreter command the lab
sets (see Part 3), and the script runs from the lab's `cap` directory.
`$H100_OD`, `$H100_1Y` and `$H100_SPOT` are the step 8 per-GPU-hour prices:
15.977, 10.225 and 2.953.

| Subcommand | Flags |
|---|---|
| `gpus` | `--params`, `--bytes-per-param`, `--kv-bytes-per-token`, `--kv-heads`, `--tokens-in-flight`, `--gpu-gib`, `--usable` |
| `plan` | `--sweep`, `--slo-ttft-s`, `--peak-rps` |
| `zones` | `--replicas`, `--gpus-per-replica`, `--gpus-per-node`, `--zones` |
| `regions` | `--peak-replicas`, `--regions`, `--ttft-s`, `--rtt-ms` |
| `cost` | `--usd-per-gpu-hour`, `--gpus`, `--tok-s`, `--slo-factor` |
| `reserve` | `--profile`, `--gpus-per-replica`, `--on-demand`, `--reserved` |
| `spot` | `--on-demand`, `--spot`, `--restart-s`, `--redo-s` |
| `api` | `--gpu-usd-per-hour`, `--tok-s`, `--in-tokens`, `--out-tokens`, `--api-in`, `--api-out` |
| `pd` | `--kv-bytes-per-token`, `--gbit`, `--efficiency`, `--prefill-tok-s` |

One example per subcommand:

```bash
$PYRUN python fleet.py gpus --params 32763876352 --bytes-per-param 2 --kv-bytes-per-token 262144 --attention-heads 40 --kv-heads 8 --tokens-in-flight 262144 --gpu-gib 80 --usable 0.9
$PYRUN python fleet.py plan --sweep sweep-mix.tsv --slo-ttft-s $SLO --peak-rps 12
$PYRUN python fleet.py zones --replicas 9 --gpus-per-replica 8 --gpus-per-node 8 --zones 3
$PYRUN python fleet.py regions --peak-replicas 12 --regions 3 --ttft-s $PLAN_TTFT --rtt-ms 71
$PYRUN python fleet.py cost --usd-per-gpu-hour $H100_OD --gpus 1 --tok-s 14991.62 --slo-factor $FACTOR
$PYRUN python fleet.py reserve --profile 20:2,4:6 --gpus-per-replica 1 --on-demand $H100_OD --reserved $H100_1Y
$PYRUN python fleet.py spot --on-demand $H100_OD --spot $H100_SPOT --restart-s 25.33 --redo-s 30
$PYRUN python fleet.py api --gpu-usd-per-hour 4.89 --tok-s 14991.62 --in-tokens 311 --out-tokens 61 --api-in 0.10 --api-out 0.50
$PYRUN python fleet.py pd --kv-bytes-per-token 57344 --gbit 25 --efficiency 0.8 --prefill-tok-s 10000
```

The `gpus` rule is the one under "GPUs per replica", and the degrees come from
`examples/serving-calc` (`python3 -I serving_calc.py tp MODEL` lists them). The
three recorded cases give tensor-parallel 1, 2 and 8.

### Load formats

Each line is one vLLM argument:

```text
--load-format runai_streamer
--model-loader-extra-config '{"concurrency":16}'
--load-format fastsafetensors
--load-format tensorizer
```

### KV transfer and offload

The connector is chosen and sized in one argument:

```text
--kv-transfer-config '{"kv_connector":"OffloadingConnector","kv_role":"kv_both","kv_connector_extra_config":{"cpu_bytes_to_use":10737418240}}'
```

The offload connector's CPU tier is sized by `cpu_bytes_to_use`. It is local
and opens no port. The ports are not flags. The security guide's 14579 is the
`kv_port` field in this JSON, for connectors that use it. NIXL uses
`VLLM_NIXL_SIDE_CHANNEL_PORT`, and Mooncake `VLLM_MOONCAKE_BOOTSTRAP_PORT`.
Allow only the pools to reach them.

### Checklist

- [ ] State the mix, from logs or the engine histograms.
- [ ] State the SLO as a TTFT p95 number, with its date and owner.
- [ ] Take the planning point: the last point at or below the knee that meets
      the SLO.
- [ ] Set GPUs per replica by the rule.
- [ ] Count N+1 and zone loss in whole nodes.
- [ ] Check region headroom: normal load per region is (R-1)/R of capacity, so
      50, 67 and 75 percent for 2, 3 and 4 regions.
- [ ] Price on cited and dated inputs, and pass them to the script.
- [ ] Measure the restart before you count spot savings.
- [ ] Pin and isolate the transfer paths: their ports reach only the pools and
      Prometheus.

## Test your understanding

1. **Why is the mix's planning point 2 users, not the knee at 4?**

    <details><summary>Show answer</summary>

    At 4 users the mix's TTFT p95 is 4.19 s, above the 2.5 s SLO, so that point
    cannot be planned even though it is the knee. At 2 users TTFT p95 is 2.46 s,
    which meets the SLO. The plan takes 2 users at 0.793 requests per second.

    </details>

2. **How many replicas does a peak of 20 requests per second need, with the
   recorded rates?**

    <details><summary>Show answer</summary>

    On the mix, ceil(20 / 0.793) = 26. On short prompts, ceil(20 / 2.276) = 9.

    </details>

3. **What is the GPUs-per-replica rule for Qwen2.5-32B-Instruct, and which
   degrees does the script try?**

    <details><summary>Show answer</summary>

    The smallest valid tensor-parallel degree that fits. The model has 40
    attention heads and 8 KV heads, so the valid degrees up to 64 are 1, 2, 4, 8
    and 40. A degree of 3 does not divide the 40 attention heads, and 5 divides
    them but not the 8 KV heads. A degree of 16 is not valid either: 16 does not
    divide 40. A degree of 40 is valid, because it divides the 40 attention heads
    and is a multiple of the 8 KV heads, so each KV head is replicated on 5 ranks.
    The lab got 2 for 64 sequences of 4,096 tokens and 8 for 32 sequences of
    32,768 tokens, on 80 GiB GPUs.

    </details>

4. **How many nodes does a 9-replica fleet need for N+1 and for a zone loss,
   with 8-GPU whole-node replicas in 3 zones?**

    <details><summary>Show answer</summary>

    10 nodes for N+1 (80 GPUs) and 15 nodes for a zone loss (120 GPUs). The lab
    printed both from `zones`.

    </details>

5. **Which region counts keep every region at or under 75 percent in normal
   load, and which uses the fewest replicas?**

    <details><summary>Show answer</summary>

    The recorded runs are 2 regions at 50 percent, 3 at 67 and 4 at 75. All three
    qualify. Four regions use the fewest replicas: 4 each, 16 in all, against 18
    for 3 regions and 24 for 2. More regions means fewer replicas and a higher
    normal load per region.

    </details>

6. **What is the SLO-met cost on Azure H100 on demand at an SLO factor of
   0.97?**

    <details><summary>Show answer</summary>

    15.977 / (14,991.62 x 0.97 x 3600) x 10^6 = 0.3052 USD per million SLO-met
    tokens, down from 0.4626 at 0.64. The formula is the cost formula in the
    cost section, which the lab's unit test checks against 12.08.

    </details>

7. **Why is the gap between the 25 and 5 Gbit/s rows a network sizing fact,
   and what does it rest on?**

    <details><summary>Show answer</summary>

    At 25 Gbit/s the transfer takes 23 percent of one prefill, and at 5 Gbit/s it
    takes 115 percent, longer than the prefill itself. The link therefore
    decides whether the split pays. The percentages rest on a prefill of 10,000
    tokens per second. Halve that speed and both shares halve.

    </details>

8. **Which control keeps one tenant's prefix from serving another tenant's
   request, and why must a connector's transfer ports stay off the outside
   network?**

    <details><summary>Show answer</summary>

    `cache_salt`: a request reuses a cached prefix only when its salt matches
    ([prefix caching][e-pc]). The connector's ports stay internal because the
    security guide lists KV cache transfer among the communications that are
    insecure by default, with messages sent unencrypted ([security guide][e1]).
    Which ports depend on the connector: `VLLM_NIXL_SIDE_CHANNEL_PORT` for NIXL, for
    example. The guide's 14579 is the `kv_port` field in the
    `--kv-transfer-config` JSON, not a flag.

    </details>

## Further reading

- Mor Harchol-Balter, *Performance Modeling and Design of Computer Systems:
  Queueing Theory in Action* (Cambridge University Press, 2013), for Little's
  law and the queue behind the knee.
- [vLLM v0.35.0 release notes][e-rel]
- [llm-d inference simulator][e-sim]
- [LMCache][e24]
- [NIXL][e22]
- [Mooncake][e23]
- [KServe documentation, local model cache][x15]
- [Azure Retail Prices API][x26]
- [NVIDIA TensorRT-LLM performance overview][x28]


[c13]: 13-operating-an-inference-engine.md
[c14]: 14-inference-autoscaling-and-cold-start.md
[c13-cited]: 13-operating-an-inference-engine.md#cited-not-run
[c15]: 15-inference-routing-and-multi-host-serving.md
[c16-gpus]: 16-sharing-a-gpu-fleet.md#where-the-gpus-come-from
[c17]: 17-serving-a-model-on-several-gpus.md
[c12-08]: 08-ml-platform-cost-and-mlops.md
[c06-06]: ../06-production-readiness/06-capacity-and-cost.md
[sec7]: ../06-production-readiness/06-capacity-and-cost.md#n1-and-zone-loss-as-arithmetic
[mr13]: ../13-grand-capstone-bookstore-platform/03-multi-region-active-active.md
[mr14]: ../14-eks-in-production-a-to-z/11-multi-region-active-active-cloud.md
[x-fleet]: ../examples/inference-fleet/fleet.py
[x-test]: ../examples/inference-fleet/test_fleet.py
[x-calc]: ../examples/serving-calc/serving_calc.py
[x-lat]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/latency-simulation.md
[x-tok]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/tokenization.md
[x-cfg]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/configuration.md
[azure]: https://learn.microsoft.com/en-us/azure/networking/azure-network-latency
[e1]: https://github.com/vllm-project/vllm/blob/v0.35.0/docs/usage/security.md
[e2]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/v1/metrics/loggers.py
[e3]: https://github.com/sgl-project/sglang/blob/v1.0.0/docs/docs/references/production_metrics.mdx
[e4]: https://github.com/sgl-project/sglang/tree/v1.0.0/docker
[e5]: https://github.com/NVIDIA/TensorRT-LLM/blob/v1.3.0/docs/source/commands/trtllm-serve/trtllm-serve.rst
[e6]: https://github.com/triton-inference-server/server/blob/v2.75.0/docs/user_guide/metrics.md
[e7]: https://github.com/ai-dynamo/dynamo/blob/v1.7.1/docs/fern/pages/reference/observability/metrics-catalog.mdx
[e8]: https://github.com/ai-dynamo/dynamo/blob/v1.7.1/docs/fern/pages/reference/observability/metrics-comparison.md
[e9]: https://github.com/ai-dynamo/dynamo/blob/v1.7.1/docs/fern/pages/developer-guide/knowledge-base/concepts/fault-tolerance/graceful-shutdown-architecture.md
[e10]: https://github.com/ai-dynamo/dynamo/tree/v1.7.1/deploy/operator/config/crd/bases
[e11]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/serve/monitoring.md
[e12]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/serve/production-guide/kubernetes.md
[e13]: https://hub.docker.com/r/lmsysorg/sglang/tags?name=xeon
[e14]: https://github.com/sgl-project/sglang/blob/v1.0.0/docs/docs/hardware-platforms/cpu_server.mdx
[e15]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49828863865
[e16]: https://huggingface.co/Qwen/Qwen2.5-32B-Instruct
[e17]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/latency-simulation.md
[e18]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/manifests/disaggregation/README.md
[e19]: https://github.com/vllm-project/vllm/blob/v0.35.0/docs/features/kv_offloading_usage.md
[e19m]: https://github.com/vllm-project/vllm/blob/main/docs/features/kv_offloading_usage.md
[e20]: https://github.com/vllm-project/vllm/blob/v0.35.0/docs/features/nixl_connector_usage.md
[e21]: https://github.com/vllm-project/vllm/blob/v0.35.0/docs/features/mooncake_connector_usage.md
[e22]: https://github.com/ai-dynamo/nixl
[e23]: https://github.com/kvcache-ai/Mooncake
[e24]: https://github.com/LMCache/LMCache
[e25]: https://github.com/vllm-project/vllm/blob/v0.35.0/docs/features/disagg_prefill.md
[x-rs]: https://github.com/vllm-project/vllm/blob/main/docs/models/extensions/runai_model_streamer.md
[x-fs]: https://github.com/vllm-project/vllm/blob/main/docs/models/extensions/fastsafetensor.md
[x-tz]: https://github.com/vllm-project/vllm/blob/main/docs/models/extensions/tensorizer.md
[x9]: https://developer.nvidia.com/blog/reducing-cold-start-latency-for-llm-inference-with-nvidia-runai-model-streamer
[x10]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/persistent-volumes/run-ai-model-streamer
[x11]: https://arxiv.org/abs/2505.23072
[tc-design]: https://github.com/vllm-project/vllm/blob/main/docs/design/torch_compile.md
[x13]: https://github.com/vllm-project/vllm/blob/main/vllm/envs.py
[x14]: https://github.com/kserve/kserve/blob/v0.21.0/config/crd/full/localmodel/serving.kserve.io_localmodelcaches.yaml
[x15]: https://github.com/kserve/website/blob/main/docs/model-serving/generative-inference/modelcache/localmodel.md
[x16]: https://github.com/kserve/website/blob/main/docs/model-serving/storage/providers/oci.md
[x17]: https://github.com/NVIDIA/cuda-checkpoint
[x26]: https://prices.azure.com/api/retail/prices
[x26b]: https://learn.microsoft.com/en-us/rest/api/cost-management/retail-prices/azure-retail-prices
[x27]: https://lambda.com/pricing
[x28]: https://nvidia.github.io/TensorRT-LLM/performance/perf-overview.html
[x29]: https://platform.claude.com/docs/en/about-claude/pricing
[e-pc]: https://github.com/vllm-project/vllm/blob/v0.35.0/docs/design/prefix_caching.md
[e-rel]: https://github.com/vllm-project/vllm/releases/tag/v0.35.0
[e-sim]: https://github.com/llm-d/llm-d-inference-sim
[e-kvt]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/config/kv_transfer.py
[e-args]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/engine/arg_utils.py
[e-health]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/entrypoints/serve/instrumentator/health.py
[e-k8s]: https://github.com/vllm-project/vllm/blob/v0.35.0/docs/deployment/k8s.md
[e-launch]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/entrypoints/launchers/launcher.py
[e-vcfg]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/config/vllm.py
[e-sgl-api]: https://github.com/sgl-project/sglang/blob/v1.0.0/docs/docs/basic_usage/native_api.mdx
[e-tb]: https://github.com/triton-inference-server/tensorrtllm_backend/blob/main/README.md
[e-triton-deploy]: https://github.com/triton-inference-server/server/blob/v2.75.0/docs/customization_guide/deploy.md
[e-ray-obs]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/serve/llm/user-guides/observability.md
[e-ray-cfg]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/serve/production-guide/config.md
[e-ray-llm]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/serve/llm/index.md
