# 14: Autoscaling and cold start for inference

> A model server that scales on CPU can look healthy while its queue grows.
> This chapter sizes the scale target from the knee, scales to zero only when
> the first request can wait for a cold start, and times each phase of that
> cold start so you know which phase to fix.

**Estimated time:** about 55 min read · about 35 min hands-on (the lab script
took 14 minutes on the runner)

**Prerequisites:** [12.13][c12-13]: the knee and the queue ·
[06.04][c06-04]: the HPA, the adapter and KEDA ·
[06.06][c06-06]: placeholder Pods and load models ·
[04.03][c04-03]: priority ·
[12.06][c12-06]: serving and the cost ceiling ·
[01.01][b0101]: the baseline every Pod here carries

**You'll know after this:**

- say why a CPU target does not see an inference queue
- choose a scaling signal, and size a per-replica target from the knee
- wire an HPA and a ScaledObject to the same query, and say which owns what
- scale to zero, and say what the first request waits for
- split a cold start into phases, and name the fix for each phase
- count what a registry serves for one node, for three Pods on one node and
  for two nodes
- size a `startupProbe` from a measured start
- name the threats that scaling and cold start open, and the control for each

<!-- tags: autoscaling, inference, hpa, keda, cold-start, queue -->

## Why this exists

[06.04][c06-04] teaches the autoscaling mechanism on a queue and on an HTTP
rate: the HPA, the adapter that serves a Prometheus query to it, and KEDA.
[09.01][c09-01] shows the other side. Its capstone HPA lists a Pods metric
that no adapter serves, so the manifest is correct and the HPA has nothing to
read.

[12.13][c12-13] reads an engine's signals and finds the knee, the concurrency
at which one replica stops keeping up. [12.06][c12-06] says that a large model
cold-starts slowly, lists the `storageUri` options, and stops there. No
chapter so far sizes a scale target from the knee, scales an engine to zero
and times what the first user waits, or measures the phases of a cold start.
This chapter does all three. The engine is a simulator, so nothing here needs
a GPU.

CPU is a poor first signal. In the 12.13 sweep at 8 users, with
`--max-num-seqs=4`, 4 requests ran and 4 waited while
`vllm:kv_cache_usage_perc` read 0.125, so the cache was 87.5 percent free. The
queue formed because every slot was taken, not because a resource ran short. A
target on a resource does not count waiting requests, so a scaler that reads
CPU can add a replica after users have already waited in line.

The fix has three parts. Choose the signal that moves first. Size its target
from the knee. Check that the path from a rising queue to a new Ready replica
is short enough for users. The rest of this chapter walks that path.

## Mental model

**Three signals, one trade-off.** Each signal answers a different question,
and each one lags by a different amount.

- **Queue depth** is the number of requests waiting in the engine. It reacts
  first. It is zero below the knee, so it says nothing while the replicas
  still keep up, and it rises as soon as a request has to wait.
- **KV cache usage**, the `kv_cache_usage_perc` metric, saturates before
  latency moves. It warns that the engine is running out of room for requests
  in flight. A high value alone does not say how many requests are waiting.
- **Time to first token** is what users feel. It lags. By the time it rises,
  the queue that caused it has been building for a while.

Use the queue as the scaling signal, KV cache usage as the early warning on
the same dashboard, and time to first token to confirm that the scaler keeps
users inside their target. None of the three is right on its own.

**How the HPA reads an Object metric.** The HPA compares a per-Pod average
with the target. For an Object metric with an `AverageValue` target, it takes
the value for the object, divides it by the current replica count, and
compares the result with the target. The count it writes is the value divided
by the target, rounded up. The source is the controller's
[replica calculator][rc], lines 311 to 325 at v1.37.0. The practical point is
that the metric you publish must be the total for the object. The HPA
divides it. You do not publish a per-Pod number.

Take a target of 2 waiting requests per replica and a total queue of 8.

- With 2 replicas, each one holds 4 waiting. That is twice the target, so the
  HPA asks for ceil(8 / 2) = 4 replicas.
- With 4 replicas, each one holds 2 waiting. That matches the target, so the
  HPA asks for ceil(8 / 2) = 4 replicas and holds.

The same total gives the same answer at both sizes, which is why the count
settles once the queue is shared out evenly.

**Target from the knee.** The knee tells you where one replica starts to
queue. In the sweep in [12.13][c12-13], the queue was 0 at 4 users and 4 at
8 users, and the knee sat at 4 users per replica, which matches
`max-num-seqs` 4. A queue target has to sit below the point where users
start to wait. The lab sets the HPA target at 2 waiting requests per replica,
half of the 4 that came with a doubled latency. That is a judgement and not a
measurement. You can move the number, but you should move it from a measured
knee and not from a guess.

**Scale to zero is split in two.** KEDA owns the step from 0 to 1 and the
step from 1 to 0. The HPA takes it from 1 to N. In the ScaledObject,
`minReplicaCount` defaults to 0, and `cooldownPeriod`, which defaults to 300
seconds, applies only when the count is going to 0. The
[ScaledObject reference][keda-so] lists both defaults. The HPA has its own
scale-to-zero path behind the `HPAScaleToZero` gate, which is enabled by
default, as the [HPA page][hpa] describes.

Scale to zero saves the most money on a model that is idle most of the day.
It also gives the first user after a quiet spell the whole cold start. That
trade is worth it only when the cold start fits what that user will accept.
Measure the cold start first, then decide the minimum.

**What a cold start is made of.** The first request after zero waits for a
chain of steps, and each step has its own time and its own fix.

1. The scheduler places a Pod on a node.
2. The node pulls the engine image, unless it is already there.
3. The engine reads its weights from a volume.
4. The engine starts, and it may have a startup duration of its own.
5. The readiness probe passes, and the Service sends the request.

A single "cold start" number hides which step to fix. A pull that takes a
long time needs a different fix from a weight read that takes a long time.
Time each step on its own, and keep the timings with the manifest that
produced them.

A startup probe is the control that keeps a slow start from being killed as a
failure. It holds the liveness and readiness probes until it passes. The
[probes page][probes] says to use one when a container usually starts for
longer than `initialDelaySeconds` plus `failureThreshold` times
`periodSeconds`. A budget sized by guesswork restarts a slow engine in the
middle of its start. Size the budget from the phases you measured.

**One pull per node, not one per Pod.** Weights and images are large, and
several Pods on one node should share a single pull. Several nodes should not
all hit the same registry at once.
[The thundering herd, sized](#the-thundering-herd-sized) covers the registry
side of that problem.

**Where routing fits.** A queue on one replica is not a queue on every
replica. Which replica takes a request is a routing decision, and it changes
how the queue spreads. [12.15][c12-15] covers routing across replicas and
hosts. The scaler and the router have to agree on what the queue means.

## Threats and controls

Scale-out and cold start open paths that a fixed replica count does not. Each
row below names one path, the control for it, and where the detail is. The
threats belong to the serving system as a whole, not to one container.

| Threat | Control | Detail |
|---|---|---|
| A request flood buys replicas | `maxReplicaCount` 4, `maxReplicas` 6, a quota, the cost ceiling | [12.06 step 3][c12-06-ceiling] |
| A monitoring outage changes the replica count | `fallback` holds 3 replicas, and the HPA holds its count | [Part A, 5](#part-a-5-deliberate-prometheus-stops) |
| Weights as a volume are code-adjacent data | Reference by digest, `readOnly: true`, namespace stays `restricted` | [12.09][c12-09] |
| An open `/metrics` endpoint that the adapter and KEDA read | A NetworkPolicy that admits only Prometheus, the k6 Pods and the front | [Part A, 1](#part-a-1-the-cluster-the-namespaces-and-the-tools) (step 4a shows a Pod refused), [12.13][c12-13] |
| A pre-pull DaemonSet and placeholder Pods hold capacity others want | A low priority class (cited, not run in this lab) | [04.03][c04-03], [06.06][headroom] |
| A registry that every node pulls from at once | Pre-pull and peer-to-peer | [The thundering herd, sized](#the-thundering-herd-sized) |

**Request floods.** Autoscaling is a cost control and a cost leak at once.
Every request that arrives can buy a replica, so the caps come first. Set a
replica cap on the scaler (the lab uses `maxReplicaCount: 4` on the
ScaledObject and `maxReplicas: 6` on the HPA), put a quota on the namespace,
and use the cost ceiling from [12.06 step 3][c12-06-ceiling] as the budget
that the caps must keep inside. A cap is a limit on what a caller can buy. The
scaler alone does not provide one.

**Fallback in an outage.** When the metric source is down, the ScaledObject
falls back to a fixed count, and the HPA on the adapter holds the count it
has. In the lab's fallback test (Part A, 5) the count is 3 replicas. The
fallback is a capacity purchase made during an outage. Put its count in the
cost review like any other replica count. Do not let a default in a template
decide it.

**Weights as a volume.** Model weights can be mounted from an OCI image or
artifact with an image volume. The image volume source is stable in Kubernetes
v1.36 and enabled by default. A `volumes` entry takes an `image` with a
`reference` and a `pullPolicy`, as the [image volumes page][iv] describes. Pin
the reference by digest, not by tag. A digest fixes what the volume holds, and
a tag can move. Mount the volume `readOnly` so that the engine cannot write
into its own weights. [12.09][c12-09] covers the model supply chain around it.

The Pod stays at `restricted`. The Pod Security `restricted` check at v1.37.0
allows the image volume source: the [code][psv] lists `image` among the
allowed volume types and tests `volume.Image != nil`. The
[Pod Security Standards page][pss] does not list image volumes among the
restricted volume types. The code was read, and the lab ran it: a `restricted`
namespace admitted the Pod in Part B, 1, so no namespace exception was needed.
When the page and the code disagree, say so in your own review.

**Open metrics.** The scaler reads the engine's `/metrics` endpoint. Any Pod
that can reach that endpoint can read the queue, and a flood can be timed
against it. A NetworkPolicy that admits only the scraper closes the path.
The lab applies that policy in Part A, 1, and shows a Pod that is not on the
list being refused. [12.13][c12-13] and
[12.09][c12-09] cover the endpoint itself.

**Pre-pull and shared capacity.** A DaemonSet that pre-pulls the engine image
warms every node, but its Pods take capacity that serving Pods need. Give it a
low priority, as [04.03][c04-03] explains, so that a serving Pod can preempt
it when the node is full. [06.06][c06-06] covers the cost side. On shared
hardware the cost is real, and [12.16][c12-16] covers that fleet.

**Registry load.** Every node that starts a Pod pulls from the registry. With
many nodes and a large image, the registry takes the whole load at once. The
pull is shared on each node. [The thundering herd, sized][herd] sizes the
registry side.

## Diagrams

### The signals and the scalers (Mermaid)

Read the diagram from left to right. The engines and the front expose their
metrics to Prometheus. Two components read from Prometheus, and each one
serves a different aggregated API group. The adapter serves
`custom.metrics.k8s.io` to the HPA. KEDA serves `external.metrics.k8s.io`
to the HPA that it manages for its own Deployment. The front is the one box
that still receives requests when no engine is running. It holds them until
an engine can take them.

```mermaid
flowchart LR
  eng["engine Pods<br/>/metrics"] -- "scraped" --> prom["Prometheus"]
  front["front<br/>holds requests at zero"] -- "scraped" --> prom
  prom -- "PromQL" --> ad["prometheus-adapter"]
  ad -- "custom.metrics.k8s.io" --> hpa["HPA sim-hpa<br/>Object metric"]
  hpa --> dep["Deployment sim-hpa"]
  prom -- "PromQL" --> keda["KEDA operator"]
  keda -- "external.metrics.k8s.io" --> kh["KEDA's managed HPA"]
  kh --> dep2["Deployment sim-keda"]
  front -. "requests" .-> eng
```

### Cold start as phases (ASCII)

A cold start runs in phases, and each phase can add delay. The timeline below
puts the phases in order. The left column is Part B of the lab, which times
the weights on a node. The right column is Part A, which times an engine
coming back from zero. They are two clusters, so the numbers do not add up
across columns. A phase that the lab did not run says "cited".

```text
Part B: weights on one node            Part A: an engine back from zero
-----------------------------------    -----------------------------------
schedule   860 ms to Ready, with the   t=+0 s    request held, no engine Pod
           image already on the node   t=+7 s    replicas 1 (polling 5 s)
node       cited, not run              t=+17 s   Ready (the engine's own
pull       3,640 ms to Ready, cold               10 s start is configured)
weights    in the same pull            t=20.27 s first answer, 20,270 ms
load       under 1 s to read it
warm-up    20 s, configured
total      25,330 ms to Ready
```

The lab does not split the 20,270 ms of Part A into these phases, because the
simulator has no weights to pull. Part B times the phases that a pull and a
read add, with a stand-in for the engine. The phase list shows where the time
goes so that you can measure your own engine the same way.

## Signals and targets

### Why CPU does not see the queue

An engine's queue is a count of requests that have no slot yet. The 12.13 sweep
shows how little else moves when it forms. At 8 users, with `--max-num-seqs=4`,
4 requests ran and 4 waited, and `vllm:kv_cache_usage_perc` read 0.125, so the
cache was 87.5 percent free ([12.13][c12-13], step 5 of its transcript). The
queue formed because every slot was taken, not because a resource ran out.

The HPA can scale on resource metrics such as CPU, or on custom and external
metrics ([HPA page][hpa]). A target on a resource watches how much of the
resource is used. It does not count requests that wait for a slot, so it can
read the same value just before and just after the queue appears. The lab does
not report the engine's CPU. This is an argument from the queue and cache
figures that the lab does have, and not a measurement of CPU.

### Three signals and what each costs

| Signal | Reacts | What it misses |
|---|---|---|
| Queue depth, `vllm:num_requests_waiting` | First: a request with no slot counts at once | It is 0 at or below the knee, so it cannot say how far below the knee the load is |
| KV cache usage, `vllm:kv_cache_usage_perc` | Before latency moves, when prompts are long | It is flat for short prompts: 0.125 at 4 and at 8 users in 12.13, while the queue went from 0 to 4 |
| Time to first token (TTFT) | Last: it is what users feel | It is a histogram over a window, so it lags the queue that caused it |

12.13 also ran 4 users with 200-word prompts and read 0.750 on the cache. So
cache usage is the better signal when prompts are long, and a poor one when
they are short. The lab scales on queue depth per replica, and on requests in
flight at the front for the case where no engine runs. It describes TTFT as a
signal and does not run it.

### A target from the knee

[12.13][c12-13] found the knee at 4 users per replica, and its engine runs with
`--max-num-seqs=4`. At 4 users the sweep measured 3.77 requests per second,
0 waiting and a p95 of 1,065 ms. At 8 users it measured 3.77 requests per
second, 4 waiting and a p95 of 2,125 ms. Past the knee the throughput is flat
and the latency doubles. The extra users add waiting, not work. The rows are in
[evidence/12-13.txt][ev1213], step 5.

The target of 2 waiting requests per replica is a judgement and not a
measurement. It holds the queue at half a batch: the sweep's 4 waiting
requests came with a doubled latency, and 2 is half of that. A target near
zero would react to every request that queues for a moment. A target of 4
would wait until latency had already doubled. The lab picks 2 and writes it
into the manifest.

### Where the stable point sits

The HPA works out the count from the ratio of the metric to its target
([HPA page][hpa]):

```text
desiredReplicas = ceil[currentReplicas x (currentMetricValue / desiredMetricValue)]
```

For an Object metric with an `AverageValue` target, the controller divides the
value by the current replica count itself, and the count it asks for is the
value over the target, rounded up. Inside the tolerance around the target it
changes nothing ([replica calculator][rc], and [06.04 section 7][s607] for the
tolerance). With W for the total that the Service reports and a target of 2
per replica, the rule is desired = ceil(W / 2).

At 24 users, with c replicas that each run 4 requests, the waiting total is
W = 24 - 4c for c up to 6. Substituting gives:

```text
desired = ceil((24 - 4c) / 2) = 12 - 2c
```

The loop holds when desired equals c, which is c = 4. There W = 8, two waiting
per replica, and the HPA keeps 4 replicas.

The formula gives the stable point, but it does not make the loop calm. The
gain is 2: an error of one replica becomes an error of two on the next
evaluation, in the opposite direction. At c = 5 the rule asks for 2 replicas,
and at c = 3 it asks for 6. So a real ramp does not settle at 4. This is
derived from the formula, and the lab does not isolate it.

The lab's ramp went 1, 5, 6, 4, 3 and back to 1 replicas (Part A, 3). Four
things shaped the path:

- **Imbalance.** A user on a keep-alive connection stays on the replica it
  reached first, so a new replica gets only the users that connect after it
  exists. In a recording that the lab ran and did not commit, 6 replicas ran
  while the waiting count stayed at 20, and p95 was 5,724 ms. Setting
  `noConnectionReuse` in k6 spread the users and gave the ramp in Part A, 3.
- **The 15 second sync.** The HPA evaluates on its sync period, 15 seconds by
  default ([06.04][c06-04]). Each decision uses a value that can be a period
  old, and a replica that is still starting adds no capacity until it is
  Ready.
- **The metric is 0 below the knee.** Once there are 4 users or fewer per
  replica the queue is empty. The metric reads 0 whatever the load is, so it
  cannot say that 6 replicas are more than 24 users need.
- **The stabilization window of 45 seconds.** The lab shortens the scale-down
  window from its default of 300 seconds (a comment in the manifest says so).
  The waiting total reached 0 at about 125 s. The count stayed at 6 until
  then, fell to 4 by 135 s and to 3 by 155 s, and reached 1 by 166 s. The
  last sample above the target was at 94 s, so the first fall came about 40 s
  later. That fits a window of this length, but the lab does not isolate it.

The signal has a limit that matters for the next section. Queue depth says
nothing below the knee, and it says nothing at all when no engine runs. A
ScaledObject that scales to zero needs a second trigger that exists at zero.

### One query, two scalers

The same queue depth can reach the HPA in two ways, and 06.04 owns both
recipes. The adapter path is in [06.04 section 5][s605]: the adapter turns a
Prometheus query into a custom metric. KEDA's Prometheus scaler is in
[06.04 section 6][s606]: KEDA runs the query and manages an HPA of its own,
with `or vector(0)` and `activationThreshold`. [06.04 section 7][s607] covers
the HPA behaviour that both paths depend on, including the scale-down window
that the lab shortens above.

What is new for inference is the target, and the two API groups. An aggregated
API group version has one provider. The adapter serves `custom.metrics.k8s.io`
and KEDA serves `external.metrics.k8s.io`, so both run in one cluster, and
neither can serve the other's group. An HPA that reads the adapter therefore
uses an Object or Pods metric, and KEDA's triggers are the external ones.
Part A, 2 shows both APIServices Available.

The adapter rule renames the series `vllm:num_requests_waiting` to
`vllm_num_requests_waiting` and groups it by Service. Prometheus's relabel
adds the `service` label to the engine's series. Both are in the lab script
(`adapter-values.yaml` and `prometheus.yml`), and this is the rule:

```yaml
rules:
  default: false
  custom:
    - seriesQuery: '{__name__="vllm:num_requests_waiting",namespace!="",service!=""}'
      resources: {overrides: {namespace: {resource: namespace}, service: {resource: service}}}
      name: {matches: "^vllm:(.*)$", as: "vllm_${1}"}
      metricsQuery: 'sum(<<.Series>>{<<.LabelMatchers>>}) by (<<.GroupBy>>)'
```

The `sum` makes the Service's value the total across replicas, which is what
the HPA expects to divide. The HPA's metric block, in full in Part A, 3, is:

```yaml
  metrics:
    - type: Object
      object:
        describedObject: {apiVersion: v1, kind: Service, name: sim-hpa}
        metric: {name: vllm_num_requests_waiting}
        target: {type: AverageValue, averageValue: "2"}
```

KEDA reads the same queue with its second trigger, and a first trigger that
still exists at zero. The next section shows both.

## Scale to zero for inference

An engine holds an accelerator whether or not it serves a request. Scale to
zero lets the platform remove the engine's Pods when nobody is asking. This
section explains what wakes an engine from zero, what the first user waits
for, when the trade is worth it, what happens when the metric source stops,
and how batch work differs. The runs are in Part A, 4 to 6 of the hands-on
section, and this section reads them.

The engine is the llm-d inference simulator from [12.13][c12-13]. Nothing here
needs a GPU. Its latencies and its startup time are configured, so read the
timings as the shape of a cold start and not as a GPU's numbers.

### What wakes the engine

At zero there is no engine, and an engine that is not running reports no
queue. The signal has to come from something that stays up. In this lab that
is the front: a 34-line Python stand-in in the lab script. It counts
`front_inflight_requests`, holds each request until an engine answers it, and
waits at most 180 seconds.

The ScaledObject has two Prometheus triggers:

- Trigger 1 is `sum(front_inflight_requests) or vector(0)` with threshold "4".
  That is one replica for every 4 requests in flight, the knee measured in
  12.13. The `or vector(0)` keeps the query at 0 when nothing is in flight,
  instead of returning no data.
- Trigger 2 is the engine's own queue, `vllm:num_requests_waiting`, with
  threshold "2". It is the same target that the HPA uses in Part A, 3.

KEDA activates the Deployment from zero only when a trigger is "greater than"
its value, not "greater than or equal to" ([KEDA scaling
deployments][keda-deploy]). The ScaledObject sets no `activationThreshold`.
The Prometheus scaler's default is 0 ([KEDA Prometheus scaler][keda-prom]), so
a single request in flight activates it. The threshold belongs to each
trigger, so a trigger that reads the engine's queue cannot wake an engine
that does not exist. After that the HPA that KEDA manages
scales from 1 to N, and KEDA moves only between 0 and 1 ([ScaledObject
spec][keda-spec]).

The front is a stand-in for a product that does the same job. The KEDA
HTTP add-on puts an interceptor in front of the workload, and the interceptor
holds the request ([HTTP add-on][http-addon], latest release v0.16.1 on
2026-12-11). Knative scales a service to zero and back, and 12.06 step 4 shows the
`InferenceService` that uses it ([KServe and Knative in 12.06][c12-06-kserve];
[Knative scale to zero][knative]). The lab runs neither. They are cited so that you can read how
they hold a request before you pick one.

### What the first user waits for

The lab sent one request to the front with no engine running (Part A, 4). The
replica count went from 0 to 1 at +7 s, and the Pod was Ready at +17 s. The
request was held until then, and the first answer took 20,270 ms. A second
request, with an engine running, took 631 ms.

The lab's `pollingInterval` is 5 s, and the default is 30 s: with the
default, the replica could have appeared up to 30 s later ([ScaledObject
spec][keda-spec]). The lab also sets `cooldownPeriod` to 20 s, and the default
is 300 s. The cooldown applies only when KEDA scales to zero, so it does not
slow the scale-up.

The engine's 10 s start is the simulator's `--startup-duration`. It makes
`/health/ready` return 503 for that long, to stand in for loading the model
([simulator configuration][sim-config]). It is a configured value and not a
measured load time. A real first request pays for more: the node may need
to be provisioned, the image and the weights pulled, the weights loaded and
the engine warmed up. The next section measures those phases one at a time. The
lab also does not split the 3 s between the Pod being Ready at +17 s and the
answer at 20.3 s.

### When it is worth it

Scale to zero is worth it when the idle time between requests is much longer
than the whole cold start, and the user can wait for the cold start. It is a
rule and not a verdict. The arithmetic is the idle accelerator hours that you
save against the cold start that the first user bears.

- Batch jobs, internal tools and a development model usually pass: the wait
  happens once, and the accelerator is free for the whole gap.
- A model that a user waits on does not pass if the gap is short. A cold start
  on every other request is the wrong trade.

When the rule does not hold, keep the capacity ready:

- A warm replica. Set `minReplicaCount` to 1, and the first request never meets
  a cold start. The accelerator runs the whole time.
- Placeholder Pods. A low-priority placeholder holds headroom, and the real Pod
  preempts it, so the real Pod does not wait for a node.
  [06.06 section 6][headroom] builds that pattern.

Measure the idle gaps of your own traffic before you choose. The lab shows the
mechanism and not the threshold for your service.

### When Prometheus stops

Part A, 5 is deliberate. It stops Prometheus, to show what the scalers do when
their signal is gone. The ScaledObject sets
`fallback: {failureThreshold: 3, replicas: 3}`. After 3 failed polls KEDA holds
3 replicas. The Deployment read `1/3` at the time of the read, with one of the
three Ready, and the ScaledObject reported `Fallback True FallbackExists`.

The HPA on the adapter has no fallback. It reported
`ScalingActive False FailedGetObjectMetric` and kept its count. With Prometheus
back, the ScaledObject returned to `Active False` and went back to zero after
the cooldown.

The fallback is a capacity purchase made during an outage. While the metric
cannot be read, KEDA cannot tell whether there is traffic, so it keeps the
count it was given, and that starts accelerator Pods. It buys protection
against an outage that coincides with load. It costs the same replicas when
there is no load. KEDA's `fallback` works for `Value` and `AverageValue`
triggers and does not apply to ScaledJobs ([ScaledObject spec][keda-spec]).

### Batch inference with a ScaledJob

A ScaledObject keeps a Deployment running, and its replicas serve traffic. A
ScaledJob starts one Job for each item it detects, and each Job runs to
completion. KEDA recommends ScaledJobs for long-running executions, one Job
per detected event ([KEDA scaling jobs][keda-jobs]).

In the lab (Part A, 6) the ScaledJob has `maxReplicaCount: 3` and one trigger,
`sum(front_batch_pending) or vector(0)` with threshold "1". Each Job takes one
item from the front and posts one request to the engine. A backlog of 3 gave
3 Jobs. Each Job ran for 5 s, and all three were Complete 6 s after the
backlog was queued.

The two objects differ in three ways:

- A ScaledObject scales a Deployment between its minimum and maximum. A
  ScaledJob creates Jobs, one per detected item, up to `maxReplicaCount`.
- A ScaledObject can have a fallback. A ScaledJob cannot.
- A ScaledObject suits a service that answers requests at any time. A
  ScaledJob suits work with a start and an end.

Pick by the shape of the work: a service that must answer at any time gets a
ScaledObject, and a queue of finite items gets a ScaledJob.

## Cold start as phases

A cold start is not one wait. It is a chain of phases, and each phase has its
own fix. The numbers below come from Part B of the lab, on a kind cluster, in
one recording. They are indicative and not a benchmark. The registry runs on
the same machine as the nodes, so the pull times say little about a registry
across a real network.

| Phase | What the lab saw | Fix for the phase |
|---|---|---|
| Schedule plus start, image present | A second Pod, with the image already on its node, was Ready 860 ms after the apply, so this is the floor for everything but the pull and the engine's own start | Spare capacity, so a node is free when the Pod arrives |
| Node provisioning | Not run: Karpenter and the Cluster Autoscaler add a node before anything else | Warm nodes, or placeholder Pods ([06.06 section 6][headroom]) |
| Image pull | 3,640 ms to Ready for a cold pull, and 3.076 s in the kubelet's event | A pre-pulled image, and a node-local cache or peer-to-peer |
| Weight download | The same pull: one layer of 335,646,909 bytes | Fewer bytes (quantization, [12.13][c12-13]), a local mirror, or peers that hold the layer |
| Load | Under 1 s to read the volume in the stand-in; a real engine's load is its own number | Measure the engine's own startup log, then a faster volume or a smaller artifact |
| Warm-up | 20 s, configured in the stand-in: it stands in for compiling and capturing graphs | A persistent compile cache (named, not run) |
| Probes | 25,330 ms to Ready for the whole stand-in start | A `startupProbe` sized to the measured start |

The kubelet's event says the pull took 3.076 s, and the lab's own clock says
the Pod was Ready 3,640 ms after the apply. The two spans differ, and they fit
together: the lab's clock starts before `kubectl apply` and stops at Ready, so
it also holds scheduling, the volume mount, the container start and the
readiness check. The 564 ms left over is those steps. Take the 3,640 ms as
apply to Ready, and the event's figure as the kubelet's own count of the pull.
The lab does not split the 564 ms any further.

The stand-in's load and warm-up are not what a real engine does, so only the
pull and its byte count carry over to your own system. The rest is yours to
measure. Karpenter and the Cluster Autoscaler are cited, not run: the lab has
no node provisioner, so the provisioning row is a gap in these numbers.

## Weights as an image volume

Image volumes are stable since Kubernetes v1.36, were first available in
v1.31, and are enabled by default. A Pod names an image in `volumes[*].image`
and mounts its content ([image volumes task][iv]). The type is
[ImageVolumeSource][ivtype], at line 8870 of the v1.37.0 source.

Four things matter for weights:

- The `reference` behaves as `pod.spec.containers[*].image` does, and pull
  secrets are assembled the same way.
- `pullPolicy` is `Always`, `Never` or `IfNotPresent`. The default is
  `IfNotPresent` for any reference except `:latest`, which defaults to
  `Always`. The lab references the image by digest, so the policy is
  `IfNotPresent`.
- The runtime must support the feature. The nodes here run
  containerd://2.3.4.
- Mount the volume `readOnly`. The container can read the weights and cannot
  change them.

The registry is `registry:3`, which is distribution v3.1.2, pinned by index
digest. It runs as a container on the kind network. Each node gets a
`hosts.toml` under `/etc/containerd/certs.d/` that sends `localhost:5001` to
the registry container, written with `docker exec` as kind's [local registry
recipe][kind-reg] does. The script refuses to run against a remote Docker
engine with two guard lines, because `docker exec` has to reach the node
containers.

The weights are a 320 MiB file of random bytes in a `FROM scratch` image with
one layer. Random bytes measure delivery and not a model: no model was loaded,
and nothing here says anything about inference quality. An OCI artifact pushed
with a tool such as oras is the alternative, and the image volumes page uses
one. The lab pushes a plain image instead, so the artifact path is cited and
not run.

### The Pod and what the kubelet does

The loader Pod (Part B, 1) runs in a namespace labelled `restricted`, with the
baseline on the Pod. The volume is the part that is new:

```yaml
  volumes:
    - name: weights
      image:
        reference: localhost:5001/weights@sha256:<digest>   # the pushed image
        pullPolicy: IfNotPresent
```

The kubelet pulls the volume's image the way it pulls a container image, and
mounts the result read-only at `/weights`. On a cold node the first Pod was
Ready 3,640 ms after the apply, and the registry served the layer in 3
requests. A second Pod on the same node, with the image present, did not pull
and was Ready after 860 ms. The mounted file was the one that the lab built:
the check compares its size and its sha256.

A restricted namespace admitted the Pod, so the lab needed no namespace
exception. The Pod Security `restricted` check at v1.37.0 lists `image` among
the allowed volume types, and the Pod Security Standards page does not. The
code and the page disagree, and the lab sides with the code because it ran.

### Pre-pull

A pre-pull moves the weight download off the start path. A DaemonSet mounts
the same weights image on every node, so each node holds the layer before a
serving Pod needs it. In the lab (Part B, 2) the DaemonSet was Ready on both
workers 4,540 ms after the apply. A Pod that then mounted the weights was
Ready in 570 ms, against 3,640 ms for the cold pull. The pre-pull pays the
download once, on the node, before any user waits.

The DaemonSet holds one small Pod per node, and it takes capacity that serving
Pods may want. Give it a low priority class so that the scheduler can evict it
for a serving Pod ([04.03][c04-03]). The lab's DaemonSet sets no
`priorityClassName`, which is what the lab ran. Add one before you use the
pattern on a shared cluster.

### Node-local caches and peer-to-peer

The pre-pull is a node-local cache, and the simplest one. Three projects go
further. None of them ran in this lab. Each is cited, with what it changes in
the arithmetic below.

- [Spegel][spegel] describes itself as "a stateless cluster local OCI registry
  mirror that enables nodes to bypass upstream registries by pulling from
  other nodes in the cluster". The registry serves the first node, and the
  rest pull from peers.
- [Dragonfly][dragonfly] describes itself as "efficient, stable, and secure
  data distribution and acceleration powered by P2P technology". The CNCF
  graduated it on 2025-10-28. Like Spegel, it moves a layer between peers.
- [Fluid][fluid] is a CNCF incubating project for dataset abstraction and
  distributed-cache acceleration. It caches data close to the compute that
  reads it.

Peer-to-peer changes one thing: every node that holds the layer becomes a
source. The bytes still have to move, but they stop all crossing one link.

## The thundering herd, sized

The herd is per node, not per Pod. The lab shows that, and it does not isolate
the mechanism. Two pieces of code are the likely cause, and they work at
different levels.

- The kubelet's `serializeImagePulls` defaults to `true`, so a node pulls one
  image at a time ([kubelet configuration types][kubelettypes], lines 561 to
  573). The field also rules out `maxParallelImagePulls`. Three Pods that name
  the same image reach the runtime one after another, and the later ones find
  the content already on the node.
- containerd's content store opens one writer per reference and retries while
  the reference is locked, so a second fetch of the same blob waits for the
  first instead of starting its own. This is reasoned from the code
  ([`OpenWriter`][containerdhelpers], lines 147 to 182). It protects pulls
  that run in parallel, which is what `maxParallelImagePulls` allows. With the
  default of serialized pulls the lock is probably never contended, and the
  lab did not run parallel pulls, so it did not test it.

### Three Pods on one node

The lab removed the weights image from the worker first. Before the Pods
started it listed the images on the node with `crictl images`, and the
listing held busybox and no weights image. That listing is the check: the
count of weights images was 0, and busybox shows that the listing works. Then
it created three Pods on that worker (Part B, 2). They were Ready 3,390 ms
after the apply, against 3,640 ms for one Pod on a cold node. The registry
served 335,646,909 bytes in 3 requests, which is the count and the bytes of
one pull. The registry log counts 3 requests per pull, so the check compares
with one pull and does not expect one request.

That is what the lab observed: one pull's bytes and request count for three
Pods on a node. It does not tell the kubelet's queue from containerd's lock.
The likely cause is the serialized pull queue plus the runtime finding the
content already present for the second and third Pod.

### Two nodes at once

Two workers pulled the same image at the same time. The registry served
671,293,818 bytes in 6 requests, which is twice the bytes of one pull. Each
node was Ready in about 4.6 s (4,610 and 4,570 ms), against 3,640 and
2,590 ms for one node alone. The herd is per node, not per Pod.

State the limits plainly. The registry and the nodes share one machine, so
the pull times say little about a laptop or a network. There is one recording
of each step, and it is the one that is committed. The single pull took
3,640 ms and 2,590 ms in it. Earlier recordings, which are not kept, ran from
1.2 s to 3.2 s, so the milliseconds are indicative. The byte counts are the
finding. They differ by a few bytes between recordings (335,646,904 to
335,646,909) and are the same within one.

### The arithmetic for N nodes

When the registry's egress is the bottleneck, every node that pulls the layer
takes its own copy of the bytes, so:

```text
time to pull everywhere = bytes x nodes / registry egress
```

The two-node run moved 671,293,818 bytes in 4.570 to 4.610 s, which is about
146 to 147 MB/s of aggregate egress. So N nodes of this 335.6 MB image would
take about N x 2.3 s. That is an extrapolation from two nodes on one machine,
and not a measurement of a production registry. Keep the label on any number
that comes from it.

Apply the formula to the BF16 7B weights from [12.13][c12-13], which are
15,231,233,024 bytes. Assume 125,000,000 bytes per second (1 Gbit/s) of
registry egress. That is an assumption and not a measurement:

- One node: 15,231,233,024 / 125,000,000 = 121.8 s.
- Ten nodes sharing the link: 10 x 121.8 s = 1,218.5 s, about 20 minutes.

A pre-pull moves these costs off the start path. The bytes are the same, but
they arrive before a Pod needs them, so the wait a user sees is shorter.
Peer-to-peer changes the divisor: every holder is a source, so the egress
grows as the layer spreads, and the time falls as more nodes hold it.

## A startupProbe from the measured start

A `startupProbe` holds off the liveness and readiness probes until it
succeeds. The [probes page][probes] recommends one when a container usually
starts in more than `initialDelaySeconds + failureThreshold x periodSeconds`.
Without one, the liveness probe can kill a slow starter before it has served
a request.

Part B, 3 shows both outcomes. The first probe is a deliberate guess, and it
is too small: a period of 1 s with 3 failures allowed gives the container 3 s.

```yaml
      startupProbe:
        httpGet: {path: /health, port: 8000}
        periodSeconds: 1
        failureThreshold: 3
```

The Pod reported `restarts=1`, with the events "Startup probe failed" (the
connection was refused) and "Killing" ("Container engine failed startup
probe, will be restarted"). The `Unhealthy` event names the Pod's address, so
the chapter's output leaves that line out.

The stand-in engine reads the whole weights file with `sha256sum`, waits a
configured 20 s of warm-up, and then serves `/health`. Measured with a
generous probe, it was Ready 25,330 ms after the apply. The volume read took
under 1 s (the script prints whole seconds and printed 0). The warm-up is a
setting, so the 20 s is configured and not measured. The weights image was
already on that node from the pre-pull, so this start holds no pull. The rest
of the 25 s is scheduling, the container start and the probe periods.

The sizing rule used here is twice the measured start, divided by the period,
rounded up. Twice 25.330 s is 50.7 s. Divided by a period of 5 s, that is
10.13, and rounded up it is `failureThreshold` 11, a budget of 55 s. The
printed line says "2 x 25 s" because the shell shows whole seconds, and the
arithmetic uses 25.330 s. The rule is this chapter's choice and not a
Kubernetes rule. The sized Pod had 0 restarts.

```yaml
      startupProbe:
        httpGet: {path: /health, port: 8000}
        periodSeconds: 5
        failureThreshold: 11        # budget 55 s: 2 x 25.330 s, over 5 s, rounded up
```

Apply the rule to your own engine: start it once with a generous probe, read
the time to Ready from its own start, and size the probe from that.

## Hands-on: scaling a simulated engine, and cold-starting weights

**Run it with its script.** The blocks below show what
[labs/12-14.sh](../examples/security-lab/labs/12-14.sh) runs, so do not paste
them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/12-14.sh`.

This section walks the transcript in order. The lab script builds two kind
clusters, one after the other. Part A is one node with Prometheus, KEDA,
prometheus-adapter and the simulator. It covers the HPA, the ramp, scale to
zero, the fallback and the ScaledJob. Part B is one control plane and two
workers, with a registry container. It covers the weights image, the herd, the
pre-pull and the `startupProbe`.

The subsections are the chapter's, and each one names the transcript steps it
covers. Part A, 1 is steps 1 to 3 and 4a, Part A, 2 is step 4, and Part A, 3 is
step 5. Part A, 4 to 6 are steps 6 to 8, and the footprint is step 9. In
Part B, subsection 1 is steps 10 to 12, subsection 2 is steps 13 to 15, and
subsection 3 is step 16. Step 17 is the footprint and the cleanup.

The engine in Part A is `llm-d-inference-sim` v1.1.0, with the flags that
[12.13][c12-13] covers. That chapter found the queue empty up to 4 users per
replica and filling above it, and the autoscalers here read that queue. Every
latency and the `--startup-duration` of the simulator are configured, not
measured on a model. In Part B the engine is busybox. It reads the real weights
volume with `sha256sum`, waits a configured 20 s, and then serves `/health`.
The script holds the manifests that this section does not print: the engines,
the front, Prometheus and the k6 Job. They are marked script-only where they
come up, as [06.06][c06-06] does for its load lab.

### Lab header

- **Tier:** A. Run it only against clusters you own: the script builds its own
  two kind clusters and a registry container, and deletes them at the end.
  Nothing here reaches a cloud account. It needs a local Docker engine (it
  refuses a remote one), `jq`, `curl`, `python3`, `awk`, `envsubst` and a free
  `127.0.0.1:5001`. It builds the local image tag `localhost:5001/weights:v1`
  and removes it at the end, so do not keep an image of that name.
- **Pins:** Kubernetes v1.37.0 on the nodes (kind v0.33.0, with the node image
  pinned by digest), kubectl v1.37.2, containerd://2.3.4 (printed in steps 2
  and 10) and Helm v4.3.3. The script downloads kind, kubectl and Helm itself,
  each at a pinned release that it checks against a published SHA-256.
- **The transcript header** says "Helm v3.22.1", "a kind cluster of 0 nodes"
  and an empty runtime. Those are the harness's boilerplate for a lab that
  makes its own clusters. The versions above come from steps 1, 2 and 10.
- **Recorded on:** a GitHub Actions runner, Ubuntu 26.04.1 LTS, kernel
  7.0.0-1020-azure, 4 vCPU, about 16 GiB of memory and Docker 29.4.2. The run
  is [actions/runs/49638858781][s4r1]. No other host recorded these numbers.
- **Timings:** the pull timings come from a runner whose registry shares the
  machine with the nodes. A laptop or a network will differ. The byte counts
  are the finding, and the milliseconds are indicative.
- **Script and transcript:** [labs/12-14.sh][lab] (953 lines: it builds two
  clusters and six workloads) and [evidence/12-14.txt][ev1214] (453 lines,
  the runner's recording, unchanged). The script has 17 numbered steps, a
  step 4a, and 21 checks, and all 21 passed.
- **Memory, measured with `docker stats` on the runner:** the Part A node
  container held 1.034 GiB at the 24-user plateau and 963 MiB at the end. In
  Part B the three nodes held 575.9, 131.4 and 138.4 MiB, and the registry
  21.8 MiB, which is 867.5 MiB together. Both parts used less than the 1.6
  and 2.2 GiB that the lab was planned for.
- **Cleanup:** steps 9 and 17 delete both clusters and the registry
  container. `kind get clusters | grep -c '^p12-14'` prints 0 at the end.

Six things did not work the first time. The lab made six recordings on the
runner and one debugging pass on a lab host before the first final one, and
the review added two more:

- **The engines exited at start.** With `--enable-kvcache` the simulator needs
  `POD_IP` in its environment, and without it the process exits with "IP should
  be defined in the environment (POD_IP) for KV cache to work". The downward
  API supplies `status.podIP`.
- **The HPA could not use the adapter's external metrics.** KEDA already
  serves `external.metrics.k8s.io`, and an aggregated API group version has one
  provider. So the adapter serves `custom.metrics.k8s.io`, and the HPA reads an
  Object metric on the Service.
- **Prometheus found no targets on the runner.** DNS service discovery found
  nothing until the names ended in a dot. A trailing dot makes a name fully
  qualified, so the node's search domains are not tried. It cost two
  recordings.
- **Keep-alive pinned the users to one replica.** With k6's connection reuse
  on, each of the 24 users stayed on the replica that existed when it
  connected. Six replicas ran, the queue stayed at 20, and the ramp finished
  583 requests with p50 5,709 ms and p95 5,724 ms. The lab now sets
  `noConnectionReuse`, and the final ramp finished 1,978 requests with p50
  955 ms and p95 2,856 ms.
- **The registry log counts 3 requests per pull.** The check compares with one
  pull instead of expecting one request.
- **A second Pod was timed at minus 62 ms.** The script read the wall clock,
  and the clock stepped back during the run (probably time sync on the
  runner, which the lab did not check). The script now
  reads the machine's uptime, which does not step, so every duration in Part B
  is from the new recording.

### Part A, 1: the cluster, the namespaces and the tools

Step 1 pins three tools, and checks each download against its published
SHA-256 before the script uses it. The check lines from the transcript are:

<!-- gate: output -->
```text
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
helm v4.3.3: sha256 6cdf79e68da335e6... matches the pin and the published file
```

After the checks, the script prints the version of each tool:

```bash
kind version; kubectl version --client | head -1; helm version --short
```

<!-- gate: output -->
```text
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
v4.3.3+gcd79a89
```

Step 2 builds a one-node kind cluster. The script writes its own kind config
with the node image pinned by digest, and with the Pod Security admission
policy that [cluster-restricted-default.yaml][kind-cfg] uses, which
[00.07][c00-07] builds a cluster from. That policy makes `restricted` the
cluster-wide default for enforce, audit and warn, so a namespace nobody labels
still gets `restricted`.

The config also runs etcd with `unsafe-no-fsync`. That setting skips the fsync
after each write, so etcd is faster on a slow disk, and it gives up the
durability that the fsync buys. The clusters are disposable, so the trade
suits the lab. Do not copy the setting to a cluster that holds data you keep.

The script creates the cluster with its `mkcluster` helper:

```bash
mkcluster p12-14-a 0
```

<!-- gate: output -->
```text
Creating cluster "p12-14-a" ...
Set kubectl context to "kind-p12-14-a"
kubectl context: kind-p12-14-a
```

<!-- gate: output -->
```text
the cluster was ready after 44 seconds
```

The node reports the Kubernetes version and the containerd version the
config pins:

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion
```

<!-- gate: output -->
```text
NAME                     KUBELET   RUNTIME
p12-14-a-control-plane   v1.37.0   containerd://2.3.4
```

The script then lists the namespaces that carry the
`pod-security.kubernetes.io/enforce=restricted` label. All three that the lab
needs are there: the adapter, the inference namespace and KEDA.

<!-- gate: output -->
```text
NAME             STATUS   AGE
p12-14-adapter   Active   1s
p12-14-infer     Active   1s
p12-14-keda      Active   1s
```

Step 3 applies the NetworkPolicy file `netpol.yaml`. The lab starts from
default-deny and adds only the connections it needs. This is the whole file:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-14-infer}
spec: {podSelector: {}, policyTypes: ["Ingress", "Egress"]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: p12-14-infer}
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: clients-egress, namespace: p12-14-infer}
spec:
  podSelector: {matchExpressions: [{key: app, operator: In, values: [k6, prom, front]}]}
  policyTypes: ["Egress"]
  egress:
    - to: [{podSelector: {matchExpressions: [{key: app, operator: In, values: [sim, front]}]}}]
      ports: [{protocol: TCP, port: 8000}, {protocol: TCP, port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: workloads-ingress, namespace: p12-14-infer}
spec:
  podSelector: {matchExpressions: [{key: app, operator: In, values: [sim, front]}]}
  policyTypes: ["Ingress"]
  ingress:
    - from: [{podSelector: {matchExpressions: [{key: app, operator: In, values: [k6, prom, front]}]}}]
      ports: [{protocol: TCP, port: 8000}, {protocol: TCP, port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: prom-ingress, namespace: p12-14-infer}
spec:
  podSelector: {matchLabels: {app: prom}}
  policyTypes: ["Ingress"]
  ingress:
    - from: [{namespaceSelector: {matchExpressions: [{key: kubernetes.io/metadata.name, operator: In, values: [p12-14-keda, p12-14-adapter]}]}}]
      ports: [{protocol: TCP, port: 9090}]
```

```bash
kubectl apply -f netpol.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-dns created
networkpolicy.networking.k8s.io/clients-egress created
networkpolicy.networking.k8s.io/workloads-ingress created
networkpolicy.networking.k8s.io/prom-ingress created
```

The first policy denies everything in the namespace. The other four open DNS,
egress from the k6, Prometheus and front Pods to the engines and the front, and
ingress to the engines and the front from those same three. The last one lets
only the KEDA and adapter namespaces reach Prometheus on its port. That is the
control for the open `/metrics` endpoint: the engines accept connections only
from the Pods that read them. Each allow is a separate object, so a reader can
remove one and see which connection breaks.

The lab then shows the control working, in step 4a, once the engines run. The
step is labelled deliberate. A Pod in a separate namespace, `p12-14-probe`,
has no policy of its own, so its egress and DNS are open. It resolves the
engine's Service name and asks for `/metrics` with a 3 second timeout.
`workloads-ingress` admits only the k6, Prometheus and front Pods of
`p12-14-infer`, so the request is refused and `wget` times out. As a control,
Prometheus, which is on the list, reads the same endpoint from the same
Service:

<!-- gate: output -->
```text
Name:   sim-hpa.p12-14-infer.svc.cluster.local
# ...
wget: download timed out
command terminated with exit code 1
probe: wget exit code 1
vllm:num_requests_waiting{model_name="chat-sim"} 0

check: the probe Pod resolves the engine's Service name: ok
check: the probe Pod's request for /metrics is refused (times out): ok
check: Prometheus, which is on the list, gets the same /metrics: ok
```

The probe resolves the name (the chapter leaves out the address line) and then
gets no answer. A timeout does not name its cause by itself, and the control
shows that the endpoint is up and answers a listed Pod. The test covers one
unlisted Pod in another namespace. It does not cover every source, and it does
not cover an unlisted Pod inside `p12-14-infer`, which `default-deny` would
also stop on egress.

### Part A, 2: KEDA, the adapter and the engines

Step 4 installs KEDA and prometheus-adapter with Helm. Both charts are pinned:
KEDA chart 2.21.0 and prometheus-adapter chart 5.4.3. Every image is pinned by
digest. The lab stays on the KEDA 2.21.0 chart so that it shares the pins in
[labs/06-04-metrics.sh](../examples/security-lab/labs/06-04-metrics.sh).

The values files for the two charts, `keda-values.yaml` and
`adapter-values.yaml`, hold the pinned image digests and the chart settings.
The lab script writes them, and they are not reprinted here. The adapter's rule
is printed in [One query, two scalers](#one-query-two-scalers).

```bash
helm install keda kedacore/keda --version 2.21.0 --namespace p12-14-keda -f keda-values.yaml --wait --timeout 5m 2>&1 | grep -E '^(NAME|STATUS|CHART)'
helm install prometheus-adapter prometheus-community/prometheus-adapter --version 5.4.3 --namespace p12-14-adapter -f adapter-values.yaml --wait --timeout 5m 2>&1 | grep -E '^(NAME|STATUS|CHART)'
```

<!-- gate: output -->
```text
NAME: keda
NAMESPACE: p12-14-keda
STATUS: deployed
NAME: prometheus-adapter
NAMESPACE: p12-14-adapter
STATUS: deployed
```

The front Deployment, the two engine Deployments (`sim-hpa` and `sim-keda`),
the Prometheus Deployment and the k6 Job are script-only: they are long, the
lab script holds them, and this section shows what they produce, as
[06.06][c06-06] does for its load lab. They all carry the baseline. The
engines differ only in name and in the simulator's `--startup-duration`:
0 s for `sim-hpa` and a configured 10 s for `sim-keda`.

Prometheus scrapes the front and both engines. The script reads the active
targets from Prometheus and prints each job with its health:

```bash
kubectl -n p12-14-infer exec deploy/prom -- wget -qO- http://localhost:9090/api/v1/targets | jq -r '.data.activeTargets[] | .labels.job + " " + .health' | sort
```

<!-- gate: output -->
```text
front up
sim-hpa up
sim-keda up
```

<!-- gate: output -->
```text
check: Prometheus scrapes the front and both engines: ok
```

Both aggregated APIs report `Available`. KEDA provides the external one and
the adapter provides the custom one:

<!-- gate: output -->
```text
NAME                              SERVICE          AVAILABLE
v1beta1.external.metrics.k8s.io   p12-14-keda      True
v1beta1.custom.metrics.k8s.io     p12-14-adapter   True
```

The script then lists the Pods in the inference namespace. Each is Ready:

<!-- gate: output -->
```text
NAME                        READY
front-7cb8f5b9d-74gdg       true
prom-575489447d-j69n7       true
sim-hpa-86bb7fddf-v5ktf     true
sim-keda-58ccbdc764-59vnh   true
```

The last check reads the queue metric through the aggregated API, for the
Service `sim-hpa`. The queue is empty at this point in the run:

<!-- gate: output -->
```text
{"describedObject":"sim-hpa","metricName":"vllm_num_requests_waiting","value":"0"}
```

That metric is `vllm_num_requests_waiting`, and the adapter is what serves
it to the HPA under `custom.metrics.k8s.io`. KEDA's ScaledObject for `sim-keda`
reads its own trigger through `external.metrics.k8s.io`. KEDA already owns the
external group, so the adapter serves the custom one. That was the fix after
the first recordings.

### Part A, 3: an HPA under a k6 ramp

Step 5 creates an HPA for `sim-hpa`. It scales on the queue, not on CPU. The
manifest is complete, with its own `kind:` line, and carries no Pod template,
so the baseline does not apply to it. The baseline applies to the Pods that the
Deployment creates, which the script builds with the lab's manifests.

```bash
kubectl apply -f - <<'YAML'
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: {name: sim-hpa, namespace: p12-14-infer}
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: sim-hpa}
  minReplicas: 1
  maxReplicas: 6
  metrics:
    - type: Object
      object:
        describedObject: {apiVersion: v1, kind: Service, name: sim-hpa}
        metric: {name: vllm_num_requests_waiting}
        target: {type: AverageValue, averageValue: "2"}
  behavior:
    scaleDown: {stabilizationWindowSeconds: 45}   # lab only: the default is 300
YAML
```

<!-- gate: output -->
```text
horizontalpodautoscaler.autoscaling/sim-hpa created
```

The fields that matter:

- `scaleTargetRef` names the Deployment the HPA scales.
- `type: Object` reads one metric from one object, here the Service `sim-hpa`.
  The HPA reads it through `custom.metrics.k8s.io`.
- `target: {type: AverageValue, averageValue: "2"}` aims for a queue of about 2
  per replica. For an Object metric with AverageValue the HPA takes the total
  queue and computes `ceil(total / target)` replicas. A total of 18 waiting
  requests with a target of 2 asks for 9 replicas, and `maxReplicas: 6` caps
  that at 6.
- `minReplicas: 1` keeps one engine running when the queue is empty.
- `scaleDown.stabilizationWindowSeconds: 45` is shorter than the default of
  300 that the [HPA reference][hpa-ref]
  gives. The lab sets 45 seconds, and the comment in the manifest says so. Keep
  the default in a cluster that takes real traffic.

The HPA starts at one replica:

<!-- gate: output -->
```text
NAME      REFERENCE            TARGETS     MINPODS   MAXPODS   REPLICAS   AGE
sim-hpa   Deployment/sim-hpa   0/2 (avg)   1         6         1          0s
```

The k6 Job drives the ramp as a closed model. Each virtual user sends its next
request when the previous one ends, so the request rate falls when latency
rises. The stages are 15 seconds up to 4 users, 10 seconds up to 24, 90
seconds at 24, 5 seconds down to 2, and 75 seconds at 2. The load and the
engine latencies are configured. The closed-model note in
[06.06][c-06-06]
explains why a closed run cannot find a knee the way an open run can.

The script samples the Deployment every 10 seconds while the ramp runs. The
sample columns are the time, the replica count, the Ready count, the total
queue, the queue per replica and the desired count:

<!-- gate: output -->
```text
t=  0s replicas=1 ready=1 waiting_total=0 waiting_per_replica=0 desired=1
t= 10s replicas=1 ready=1 waiting_total=0 waiting_per_replica=0 desired=1
t= 21s replicas=1 ready=1 waiting_total=5 waiting_per_replica=0 desired=1
t= 31s replicas=5 ready=5 waiting_total=20 waiting_per_replica=15 desired=5
t= 41s replicas=5 ready=5 waiting_total=11 waiting_per_replica=2200m desired=5
t= 52s replicas=5 ready=5 waiting_total=3 waiting_per_replica=2200m desired=5
t= 62s replicas=5 ready=5 waiting_total=3 waiting_per_replica=2 desired=5
t= 72s replicas=5 ready=5 waiting_total=10 waiting_per_replica=2 desired=5
t= 84s replicas=5 ready=5 waiting_total=8 waiting_per_replica=2 desired=5
t= 94s replicas=6 ready=6 waiting_total=4 waiting_per_replica=2400m desired=6
t=104s replicas=6 ready=6 waiting_total=7 waiting_per_replica=1334m desired=6
t=114s replicas=6 ready=6 waiting_total=3 waiting_per_replica=1334m desired=6
t=125s replicas=6 ready=6 waiting_total=0 waiting_per_replica=1 desired=6
t=135s replicas=4 ready=4 waiting_total=0 waiting_per_replica=0 desired=4
t=145s replicas=4 ready=4 waiting_total=0 waiting_per_replica=0 desired=4
t=155s replicas=3 ready=3 waiting_total=0 waiting_per_replica=0 desired=3
t=166s replicas=1 ready=1 waiting_total=0 waiting_per_replica=0 desired=1
t=176s replicas=1 ready=1 waiting_total=0 waiting_per_replica=0 desired=1
t=186s replicas=1 ready=1 waiting_total=0 waiting_per_replica=0 desired=1
```

The replica count goes 1, 5, 6, 4, 3 and then 1. Each change is a rescale in the
events further down. Read the table from the top:

- The queue formed at t=21 s, with 5 waiting. The HPA jumped to 5 replicas at
  t=31 s. The default scale-up policies add at most 4 Pods or 100 percent of
  the running replicas every 15 seconds ([HPA page][hpa-ref]), and 1 plus 4 is
  5.
- It settled at 5 to 6 replicas while the waiting total fell from 20 to
  between 3 and 11. The per-replica column reads above the target of 2 at
  four samples: 15 at 31 s, 2200m at 41 s and 52 s, and 2400m at 94 s, the
  sample at which the sixth replica appears. The HPA acts on its own sync
  period, not on each k6 sample.
- The load dropped to 2 users at about t=120 s. The queue emptied, and the
  count stayed at 6 until about 125 s, then fell to 4, to 3 and to 1.

[Signals and targets](#where-the-stable-point-sits) says why the path is not
smooth. Keep-alive is the trap to avoid: with k6's connection reuse on, the
same ramp pinned the users to the first replica, and 6 replicas ran with a
queue of 20 (see "Six things did not work the first time" above).

The k6 run finished with its summary line:

```bash
grep '^LOAD' ramp.log
```

<!-- gate: output -->
```text
LOAD requests=1978 p50_ms=955 p95_ms=2856 failed=0
```

The p95 is a closed-model number. It measures the configured engine latencies
under this ramp, with the users held to closed-loop requests. It is not a time
to first token, and the lab does not measure TTFT.

The HPA's own events record each change. The script prints them with the
`describe` output and cuts each line to 150 columns:

<!-- gate: output -->
```text
Events:
  Type    Reason             Age    From                       Message
  ----    ------             ----   ----                       -------
  Normal  SuccessfulRescale  2m53s  horizontal-pod-autoscaler  New size: 5; reason: external metric vllm_num_requests_waiting(nil) above target
  Normal  SuccessfulRescale  113s   horizontal-pod-autoscaler  New size: 6; reason: external metric vllm_num_requests_waiting(nil) above target
  Normal  SuccessfulRescale  68s    horizontal-pod-autoscaler  New size: 4; reason: All metrics below target
  Normal  SuccessfulRescale  53s    horizontal-pod-autoscaler  New size: 3; reason: All metrics below target
  Normal  SuccessfulRescale  38s    horizontal-pod-autoscaler  New size: 1; reason: All metrics below target
```

The events say "external metric" even though the HPA uses an Object metric
on the custom metrics API. That is the controller's event text for the metric
types it reads through the metrics APIs, and the HPA spec at step 5 is the
source of truth. The first two events scale up on the queue. The last three scale down once
the metric is below target. The scale-up step is bounded by the HPA's default
policy, which adds at most 4 Pods or 100 percent of the running replicas every
15 seconds. The [HPA reference][hpa-ref]
lists the default. A target that asks for a larger jump takes more than one
period to reach.

<!-- gate: output -->
```text
check: the HPA grew the Deployment past one replica under the ramp: ok
check: the HPA went back to one replica once the queue emptied: ok
```

Part A, 3 ends with the engine back at one replica and the queue empty. The
next three subsections use the second Deployment, `sim-keda`, and the front.

### Part A, 4: to zero and the first request

The ScaledObject below points at the engine Deployment, `sim-keda`, with
`minReplicaCount: 0`. Its two Prometheus triggers read two signals: the
front's in-flight requests, which exist even when no engine runs, and the
engine queue that the HPA from Part A, step 5 targets. The `fallback` block
is what the next step tests.

The `pollingInterval` and `cooldownPeriod` lines are shortened for the lab.
The defaults are 30 s and 300 s in the
[ScaledObject reference][keda-so].

```bash
kubectl apply -f - <<'YAML'
apiVersion: keda.sh/v1alpha1
kind: ScaledObject
metadata: {name: sim-keda, namespace: p12-14-infer}
spec:
  scaleTargetRef: {name: sim-keda}
  pollingInterval: 5               # lab only: the default is 30
  cooldownPeriod: 20               # lab only: the default is 300
  minReplicaCount: 0
  maxReplicaCount: 4
  fallback: {failureThreshold: 3, replicas: 3}
  triggers:
    - type: prometheus             # what the front holds: the signal that exists at zero
      metadata:
        serverAddress: http://prom.p12-14-infer.svc:9090
        query: sum(front_inflight_requests) or vector(0)
        threshold: "4"             # one replica per 4 requests in flight: the knee
    - type: prometheus             # what the engines report: the queue
      metadata:
        serverAddress: http://prom.p12-14-infer.svc:9090
        query: sum(vllm:num_requests_waiting{job="sim-keda"}) or vector(0)
        threshold: "2"             # the same target as the HPA
YAML
```

<!-- gate: output -->
```text
scaledobject.keda.sh/sim-keda created
```

Read `READY` and `ACTIVE` in the first table. The engine is at zero, and
`ACTIVE` stays `Unknown` until KEDA has polled the triggers.

```bash
kubectl -n p12-14-infer get scaledobject sim-keda
kubectl -n p12-14-infer get deploy sim-keda
```

<!-- gate: output -->
```text
NAME       SCALETARGETKIND      SCALETARGETNAME   MIN   MAX   READY   ACTIVE    FALLBACK   PAUSED   TRIGGERS     AUTHENTICATIONS   AGE
sim-keda   apps/v1.Deployment   sim-keda          0     4     True    Unknown   Unknown    False    prometheus                     2s
NAME       READY   UP-TO-DATE   AVAILABLE   AGE
sim-keda   0/0     0            0           4m57s

check: KEDA took the idle engine to zero: ok
```

The lab then sent one request to the front with no engine running. It
checked the replica count and readiness each second until the answer came
back. The poll is a script step, so the transcript shows its output only.

<!-- gate: output -->
```text
t=+0s replicas=0 ready=
t=+7s replicas=1 ready=
t=+17s replicas=1 ready=1
```

The replica was Ready at 17 s, and the answer came at 20.3 s, so the first
request waited for the Pod as well as for KEDA. The second request, sent
while the engine was running, did not wait.

```bash
sed -n 's/.*msg="\(FIRST [^"]*\)".*/first request after zero: \1/p' first.log
```

<!-- gate: output -->
```text
first request after zero: FIRST ms=20270 status=200
```

```bash
sed -n 's/.*msg="\(FIRST [^"]*\)".*/second request, an engine running:  \1/p' warm.log
```

<!-- gate: output -->
```text
second request, an engine running:  FIRST ms=631 status=200
```

<!-- gate: output -->
```text
check: the first request waited longer than the 10 s the engine takes to load: ok
check: the second request did not wait: ok
```

```bash
kubectl -n p12-14-infer get scaledobject sim-keda
```

<!-- gate: output -->
```text
NAME       SCALETARGETKIND      SCALETARGETNAME   MIN   MAX   READY   ACTIVE   FALLBACK   PAUSED   TRIGGERS     AUTHENTICATIONS   AGE
sim-keda   apps/v1.Deployment   sim-keda          0     4     True    False    False      False    prometheus                     46s
```

### Part A, 5 (deliberate): Prometheus stops

This step is deliberate. The lab scales Prometheus to zero, so the
ScaledObject loses both triggers and has to use its fallback: three replicas
after three failed reads. The HPA loses its metric at the same time, and its
`ScalingActive` condition goes `False`. The lab restores Prometheus at the
end of the step.

```bash
kubectl -n p12-14-infer scale deploy/prom --replicas=0
```

<!-- gate: output -->
```text
deployment.apps/prom scaled
```

```bash
kubectl -n p12-14-infer get scaledobject sim-keda
kubectl -n p12-14-infer get deploy sim-keda
kubectl -n p12-14-infer get scaledobject sim-keda -o jsonpath='{range .status.conditions[*]}{.type}{" "}{.status}{" "}{.reason}{"\n"}{end}'
```

<!-- gate: output -->
```text
NAME       SCALETARGETKIND      SCALETARGETNAME   MIN   MAX   READY   ACTIVE   FALLBACK   PAUSED   TRIGGERS     AUTHENTICATIONS   AGE
sim-keda   apps/v1.Deployment   sim-keda          0     4     True    True     True       False    prometheus                     77s
NAME       READY   UP-TO-DATE   AVAILABLE   AGE
sim-keda   1/3     3            1           6m12s
Ready True ScaledObjectReady
Active True ScalerActive
Fallback True FallbackExists
Paused False 
HPAActive True ScalingDisabled
```

The Deployment shows `1/3`: the fallback asked for three replicas, and one
of them was Ready at the time of the read. The condition `Fallback True` with
reason `FallbackExists` is the signal to look for.

```bash
kubectl -n p12-14-infer get hpa sim-hpa -o jsonpath='{range .status.conditions[*]}{.type}{" "}{.status}{" "}{.reason}{"\n"}{end}'
```

<!-- gate: output -->
```text
AbleToScale True SucceededGetScale
ScalingActive False FailedGetObjectMetric
ScalingLimited True TooFewReplicas
ScaledToZero False NotScaledToZero
```

<!-- gate: output -->
```text
check: KEDA held the fallback replica count while Prometheus was down: ok
```

```bash
kubectl -n p12-14-infer scale deploy/prom --replicas=1
kubectl -n p12-14-infer get scaledobject sim-keda
kubectl -n p12-14-infer get deploy sim-keda
```

<!-- gate: output -->
```text
deployment.apps/prom scaled
# ...
NAME       SCALETARGETKIND      SCALETARGETNAME   MIN   MAX   READY   ACTIVE   FALLBACK   PAUSED   TRIGGERS     AUTHENTICATIONS   AGE
sim-keda   apps/v1.Deployment   sim-keda          0     4     True    False    False      False    prometheus                     95s
NAME       READY   UP-TO-DATE   AVAILABLE   AGE
sim-keda   0/0     0            0           6m30s
```

### Part A, 6: a ScaledJob

A ScaledJob suits work that has a start and an end. KEDA schedules one Job
per detected item, so each item gets its own Pod, its own deadline and its
own exit status. The Job template carries the baseline in full, with
`backoffLimit: 0` so a failed item is not retried silently.

```bash
kubectl apply -f - <<'YAML'
apiVersion: keda.sh/v1alpha1
kind: ScaledJob
metadata: {name: batch, namespace: p12-14-infer}
spec:
  pollingInterval: 5
  maxReplicaCount: 3
  successfulJobsHistoryLimit: 5
  triggers:
    - type: prometheus
      metadata:
        serverAddress: http://prom.p12-14-infer.svc:9090
        query: sum(front_batch_pending) or vector(0)
        threshold: "1"             # one Job per item
  jobTargetRef:
    backoffLimit: 0
    activeDeadlineSeconds: 120
    template:
      metadata: {labels: {app: k6}}
      spec:
        restartPolicy: Never
        automountServiceAccountToken: false
        securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
        containers:
          - name: item
            image: busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
            command: ["sh", "-c", "wget -qO- --post-data '' http://front:8080/batch/take >/dev/null && wget -qO- --header 'Content-Type: application/json' --post-data '{\"model\":\"chat-sim\",\"max_tokens\":24,\"min_tokens\":24,\"messages\":[{\"role\":\"user\",\"content\":\"batch item\"}]}' http://sim-hpa:8000/v1/chat/completions >/dev/null && echo done"]
            resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 32Mi}}
            securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
YAML
```

<!-- gate: output -->
```text
scaledjob.keda.sh/batch created
```

The `front` takes a batch item when the ScaledJob asks for one. The lab
queues three items with one request, then checks the answer.

```bash
kubectl -n p12-14-infer exec deploy/front -- python -c "import urllib.request as u; print(u.urlopen(u.Request('http://localhost:8080/batch?n=3', data=b'')).status)"
```

<!-- gate: output -->
```text
200
```

Three Jobs should appear, one per item, and each Job's log should end in
`done`. The `uniq -c` count in the last line shows how many Jobs printed it.

```bash
kubectl -n p12-14-infer get jobs -l scaledjob.keda.sh/name=batch
kubectl -n p12-14-infer logs -l scaledjob.keda.sh/name=batch --tail=1 | sort | uniq -c
```

<!-- gate: output -->
```text
NAME          STATUS     COMPLETIONS   DURATION   AGE
batch-6f4fc   Complete   1/1           5s         6s
batch-l9ngl   Complete   1/1           5s         6s
batch-p4qxx   Complete   1/1           5s         6s
      3 done
```

<!-- gate: output -->
```text
check: the ScaledJob ran three Jobs for three items: ok
```

The ScaledJob's own documentation covers the other fields, such as
`successfulJobsHistoryLimit`, in the
[ScaledJob reference](https://keda.sh/docs/2.21/concepts/scaling-jobs/).

### Part B, 1: a registry, an image of weights and an image volume

This part covers steps 10 to 12. Part B needs a second cluster and a registry.
The registry is a container named `p12-14-registry`, started from `registry:3`
(distribution v3.1.2), pinned by index digest, on the kind network. The
cluster has one control plane and two workers, and the lab's `mkcluster`
helper builds it. The script then labels the namespace `p12-14-weights` as
`restricted`, starts the registry, and writes a `hosts.toml` into each worker:

```bash
mkcluster p12-14-b 2
kubectl create namespace p12-14-weights
kubectl label namespace p12-14-weights pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
docker run -d --name p12-14-registry --network kind -p 127.0.0.1:5001:5000 registry:3@sha256:478f5cb50b0be69cec368703677c25cfc92f69b47dc35ad0d79f797f461f00d2
for n in p12-14-b-worker p12-14-b-worker2; do
  docker exec $n mkdir -p /etc/containerd/certs.d/localhost:5001
  printf '[host."http://p12-14-registry:5000"]\n  capabilities = ["pull", "resolve"]\n' | docker exec -i $n sh -c 'cat >/etc/containerd/certs.d/localhost:5001/hosts.toml'
done
kubectl get nodes -o custom-columns=NAME:.metadata.name,RUNTIME:.status.nodeInfo.containerRuntimeVersion
docker exec p12-14-b-worker cat /etc/containerd/certs.d/localhost:5001/hosts.toml
```

<!-- gate: output -->
```text
Creating cluster "p12-14-b" ...
Set kubectl context to "kind-p12-14-b"
kubectl context: kind-p12-14-b

the cluster was ready after 39 seconds
# ...
NAME                     RUNTIME
p12-14-b-control-plane   containerd://2.3.4
p12-14-b-worker          containerd://2.3.4
p12-14-b-worker2         containerd://2.3.4
[host."http://p12-14-registry:5000"]
  capabilities = ["pull", "resolve"]
```

The `hosts.toml` line is what lets a node pull `localhost:5001/...` from the
registry container. The [kind local registry guide][kind-reg] explains the
same wiring.

The weights are 320 MiB of random bytes in one file. The build context is a
directory named `weights/`, with a `Dockerfile` that is `FROM scratch` and
copies the file, so the image is one layer.

```bash
mkdir weights && dd if=/dev/urandom of=weights/model.safetensors bs=1M count=320
printf 'FROM scratch\nCOPY model.safetensors /model.safetensors\n' >weights/Dockerfile
docker build -q --provenance=false --sbom=false -t localhost:5001/weights:v1 weights/ >/dev/null && docker push localhost:5001/weights:v1 2>&1 | tee push.txt | tail -1
jq -c '{layers: [.layers[] | {size, digest}]}' <<<"$MANIFEST"
```

`$MANIFEST` holds the registry's manifest for the image, which the script reads
just before the `jq` line. The lab references the image by digest from here
on, and not by the `v1` tag.

<!-- gate: output -->
```text
v1: digest: sha256:38fa65bbe401f223498ff23d30d680c56f1ffc72584bd30d1b5a25a630c87412 size: 504
# ...
{"layers":[{"size":335646909,"digest":"sha256:113fc3d654e1e5099cbbce18f5e13f438dbc128b7f30b6205c54ed9ca24c9787"}]}

check: the registry holds a one-layer image of about 320 MiB: ok
weights reference: localhost:5001/weights@sha256:38fa65bbe401f223498ff23d30d680c56f1ffc72584bd30d1b5a25a630c87412
```

The loader Pod mounts the image as a volume. The script's `mkpod` helper
writes it, once for each Pod that the lab times, and this is the manifest for
`loader-1` on the first worker. The Pod runs the baseline, and its `/weights`
mount is read-only. A default-deny NetworkPolicy covers the namespace, and the
kubelet pulls the image from outside the Pod, so the pull needs no rule. Step
10 of the script applies it, and so it is not in the commands above. The
policy is these lines:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-14-weights}
spec: {podSelector: {}, policyTypes: ["Ingress", "Egress"]}
```

Step 10 also writes the `hosts.toml` that the transcript prints, and it
pre-pulls busybox on each worker, so that the timings below do not include
that image.

```yaml
apiVersion: v1
kind: Pod
metadata: {name: loader-1, namespace: p12-14-weights, labels: {app: loader}}
spec:
  nodeSelector: {kubernetes.io/hostname: p12-14-b-worker}
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
      command: ["sh", "-c", "ls -l /weights; sleep 3600"]
      resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 32Mi}}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      volumeMounts: [{name: weights, mountPath: /weights, readOnly: true}, {name: tmp, mountPath: /tmp}]
  volumes:
    - name: weights
      image: {reference: "localhost:5001/weights@sha256:38fa65bbe401f223498ff23d30d680c56f1ffc72584bd30d1b5a25a630c87412", pullPolicy: IfNotPresent}
    - {name: tmp, emptyDir: {}}
```

The timed run follows. The `echo` line is the lab's own summary of the
numbers. The other lines are the Pod's phase, its log and its events.

```bash
echo "Pod Ready $ONE_MS ms after the apply; the layer is $LSIZE bytes; the registry served $((B1 - B0)) bytes in $ONE_GETS requests"
kubectl -n p12-14-weights get pod loader-1 -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName
kubectl -n p12-14-weights logs loader-1
kubectl -n p12-14-weights get events --field-selector involvedObject.name=loader-1 -o custom-columns=REASON:.reason,MESSAGE:.message --no-headers | cut -c1-170
```

<!-- gate: output -->
```text
Pod Ready 3640 ms after the apply; the layer is 335646909 bytes; the registry served 335646909 bytes in 3 requests
NAME       PHASE     NODE
loader-1   Running   p12-14-b-worker
total 327680
-rw-r--r--    1 root     root     335544320 Dec 15 20:32 model.safetensors
Scheduled   Successfully assigned p12-14-weights/loader-1 to p12-14-b-worker
Pulling     Pulling image "localhost:5001/weights@sha256:38fa65bbe401f223498ff23d30d680c56f1ffc72584bd30d1b5a25a630c87412"
Pulled      Successfully pulled image "localhost:5001/weights@sha256:38fa65bbe401f223498ff23d30d680c56f1ffc72584bd30d1b5a25a630c87412" in 3.076s (3.076s including waiting
Pulled      Container image "busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028" already present on machine and can be accessed by the
Created     Container created
Started     Container started

check: the Pod mounted the 320 MiB file from the image volume: ok
check: the mounted file is the file that was built (sha256): ok
```

The Pod was admitted by a `restricted` namespace, with an image volume in its
spec, and no exception was needed. The first pull took 3,640 ms from apply to
Ready, and the registry served the layer in 3 requests. The `ls` output shows
a file of 335,544,320 bytes, which is the 320 MiB that the build made. The
layer is 102,589 bytes larger than the file. The `cut -c1-170` at the end of
the events command is why the `Pulled` lines stop where they do. The kubelet's
event reports 3.076 s for the pull, and the lab's clock reports 3,640 ms from
before the apply to Ready. The 564 ms between them is scheduling, the mount,
the container start and the readiness check, which the lab does not split.

A second Pod, on the same worker with the image already present, was Ready
after 860 ms.

<!-- gate: output -->
```text
Pod Ready 860 ms after the apply (the first took 3640 ms)
```

### Part B, 2: three Pods, two nodes, a pre-pull

Three Pods on one node should cost one pull, not three. The lab evicts the
weights image first, then counts the images on the node before any Pod
exists. `imgs` is the script's helper for `docker exec <node> crictl images`.
Busybox is the control: it was pre-pulled, so a listing that shows it and no
weights image is a listing that works.

```bash
imgs $W1 | grep -E 'IMAGE|busybox|weights'
echo "weights images on worker 1 after the eviction, before the Pods: $(imgs $W1 | grep -c weights)"
```

<!-- gate: output -->
```text
IMAGE                                           TAG                  IMAGE ID            SIZE
docker.io/library/busybox                       <none>               6829467b9c16a       2.22MB
weights images on worker 1 after the eviction, before the Pods: 0

check: busybox is listed on worker 1 (the listing works): ok
check: no weights image is left on worker 1 before the Pods start: ok
```

Then the three Pods are created on that worker, and the registry's counters
are read when they are all Ready.

```bash
echo "three Pods on one node, all Ready $THREE_MS ms after the apply; the registry served $((B1 - B0)) bytes in $((G1 - G0)) requests (one pull: $ONE_GETS requests)"
```

<!-- gate: output -->
```text
three Pods on one node, all Ready 3390 ms after the apply; the registry served 335646909 bytes in 3 requests (one pull: 3 requests)

check: three Pods on one node cost the registry one pull, not three: ok
```

The registry saw the bytes and the request count of one pull for three Pods.
That the kubelet queued the pulls, or that containerd shared one fetch, is
the likely reading and not something this step separates.

Two nodes that pull at once are a different case. Each node has its own
containerd, so each one fetches the layer.

```bash
echo "two nodes pulling at once: worker 1 Ready $M1 ms, worker 2 Ready $M2 ms after the apply; the registry served $((B1 - B0)) bytes in $((G1 - G0)) requests"
echo "one node alone (step 12): $ONE_MS ms; one node, three Pods (step 13): $THREE_MS ms"
```

<!-- gate: output -->
```text
two nodes pulling at once: worker 1 Ready 4610 ms, worker 2 Ready 4570 ms after the apply; the registry served 671293818 bytes in 6 requests
one node alone (step 12): 3640 ms; one node, three Pods (step 13): 3390 ms

check: two nodes cost the registry two pulls: ok
```

The single pull was then run a second time, to measure the spread between
two recordings of the same thing.

<!-- gate: output -->
```text
one node alone, a second time: 2590 ms (the first time: 3640 ms)
```

A pre-pull DaemonSet puts the image on every worker before a Pod needs it.
It mounts the same image volume and sleeps, so the kubelet pulls the layer
and keeps it. The `IfNotPresent` policy means a node with the image does not
ask the registry again.

```bash
BUSYBOX=busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
WREF=localhost:5001/weights@sha256:38fa65bbe401f223498ff23d30d680c56f1ffc72584bd30d1b5a25a630c87412
kubectl apply -f - <<YAML
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: prepull, namespace: p12-14-weights}
spec:
  selector: {matchLabels: {app: prepull}}
  template:
    metadata: {labels: {app: prepull}}
    spec:
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: sleep
          image: $BUSYBOX
          command: ["sleep", "infinity"]
          resources: {requests: {cpu: 5m, memory: 4Mi}, limits: {memory: 16Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          volumeMounts: [{name: weights, mountPath: /weights, readOnly: true}]
      volumes:
        - name: weights
          image: {reference: $WREF, pullPolicy: IfNotPresent}
YAML
```

<!-- gate: output -->
```text
daemonset.apps/prepull created
```

The lab times the DaemonSet's Ready state, then starts a Pod that mounts the
weights. It also lists the images on one worker to confirm the layer is
there.

```bash
echo "DaemonSet Ready on both workers after $DS_MS ms; a Pod that mounts the weights then took $AFTER_MS ms (a cold pull took $ONE_MS ms)"
docker exec p12-14-b-worker2 crictl images 2>/dev/null | grep -E 'IMAGE|weights'
```

<!-- gate: output -->
```text
DaemonSet Ready on both workers after 4540 ms; a Pod that mounts the weights then took 570 ms (a cold pull took 3640 ms)
IMAGE                                           TAG                  IMAGE ID            SIZE
localhost:5001/weights                          <none>               e26fbf9289040       336MB

check: the pre-pulled Pod started faster than the cold pull: ok
```

Three Pods on one node cost the registry one pull, and two nodes cost two.
The DaemonSet was Ready on both workers 4,540 ms after the apply, since the
two nodes pulled at once, and a Pod that then mounted the weights was Ready in
570 ms. The `crictl images` line shows the layer on the node (336MB). The
DaemonSet sets no `priorityClassName`, which is what the lab ran. Add a low
one before you use the pattern on a shared cluster
([04.03][c04-03]). Part B, 2 is the evidence for the arithmetic in
[The thundering herd, sized](#the-thundering-herd-sized).

### Part B, 3: a startupProbe from the measured start

This part is step 16, and it starts with a deliberate wrong guess. The stand-in
engine reads the whole weights file with `sha256sum`, prints how long that
took, waits a configured 20 s, and then serves `/health` with `httpd`. A
`startupProbe` that checks every 1 s and allows 3 failures gives it 3 s to
start, and it needs about 25 s, so the kubelet kills the container before it
can answer.

The script's `mkengine` helper writes one Pod three times, with a different
probe each time: `guess` (period 1, 3 failures), `measured` (period 5, 60
failures, a generous probe that reads the start time) and `sized`. This is the
`sized` Pod with the weights mounted read-only and the baseline on it:

```yaml
apiVersion: v1
kind: Pod
metadata: {name: sized, namespace: p12-14-weights, labels: {app: loader}}
spec:
  nodeSelector: {kubernetes.io/hostname: p12-14-b-worker2}
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: engine
      image: busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
      command: ["sh", "-c", "s=$(date +%s); sha256sum /weights/model.safetensors >/tmp/sum; echo load_s=$(($(date +%s)-s)); sleep 20; echo warm_s=20; mkdir -p /tmp/www; echo ok >/tmp/www/health; exec httpd -f -p 8000 -h /tmp/www"]
      startupProbe: {httpGet: {path: /health, port: 8000}, periodSeconds: 5, failureThreshold: 11}
      livenessProbe: {httpGet: {path: /health, port: 8000}, periodSeconds: 5, failureThreshold: 3}
      readinessProbe: {httpGet: {path: /health, port: 8000}, periodSeconds: 5}
      resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 64Mi}}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      volumeMounts: [{name: weights, mountPath: /weights, readOnly: true}, {name: tmp, mountPath: /tmp}]
  volumes:
    - name: weights
      image: {reference: "localhost:5001/weights@sha256:38fa65bbe401f223498ff23d30d680c56f1ffc72584bd30d1b5a25a630c87412", pullPolicy: IfNotPresent}
    - {name: tmp, emptyDir: {}}
```

The `guess` Pod reads like this. The events show the kill. The `Unhealthy` line
is trimmed, because it names a Pod address:

```bash
kubectl -n p12-14-weights get pod guess -o jsonpath='restarts={.status.containerStatuses[0].restartCount} ready={.status.containerStatuses[0].ready}{"\n"}'
kubectl -n p12-14-weights get events --field-selector involvedObject.name=guess -o custom-columns=REASON:.reason,MESSAGE:.message --no-headers | grep -E 'Unhealthy|Killing' | head -3 | cut -c1-150
```

<!-- gate: output -->
```text
restarts=1 ready=false
# ...
Killing     Container engine failed startup probe, will be restarted
```

<!-- gate: output -->
```text
check: the guessed startupProbe killed the container before it could serve: ok
```

The fix is to measure the start once with a generous probe, and then size the
probe from that number. The `measured` Pod logs its own load time and the
configured warm-up. The lab's summary follows:

```bash
kubectl -n p12-14-weights logs measured
echo "Ready $MEAS_MS ms after the apply, of which the volume read took ${LOAD_S}s and the configured warm-up 20 s"
echo "sizing: 2 x $((MEAS_MS / 1000)) s, divided by a 5 s period, rounded up: failureThreshold $FAILS_NEEDED"
```

<!-- gate: output -->
```text
load_s=0
warm_s=20
Ready 25330 ms after the apply, of which the volume read took 0s and the configured warm-up 20 s
sizing: 2 x 25 s, divided by a 5 s period, rounded up: failureThreshold 11
```

The line says "2 x 25 s" because the shell prints whole seconds. The script
works with 25.330 s: twice that is 50.7 s, over a 5 s period is 10.13, and
rounded up it is 11. The weights were already on that node from the pre-pull,
so the 25 s holds no pull. The sized Pod then started with no restart, and
the second command reads back the probe it was given:

```bash
kubectl -n p12-14-weights get pod sized -o jsonpath='restarts={.status.containerStatuses[0].restartCount} ready={.status.containerStatuses[0].ready}{"\n"}'
kubectl -n p12-14-weights get pod sized -o jsonpath='startupProbe: period {.spec.containers[0].startupProbe.periodSeconds} s, failureThreshold {.spec.containers[0].startupProbe.failureThreshold}, budget {.spec.containers[0].startupProbe.periodSeconds}x{.spec.containers[0].startupProbe.failureThreshold} s{"\n"}'
```

<!-- gate: output -->
```text
restarts=0 ready=true
startupProbe: period 5 s, failureThreshold 11, budget 5x11 s

check: the sized startupProbe let the engine start with no restart: ok
```

The [probes page][probes] explains when a `startupProbe` holds off the other
two probes.

### The footprint

The footprint has two readings, both taken with `docker stats` on the
runner. Part A's reading comes with every workload of Part A up, at the
24-user plateau of the ramp. Part B's comes with the registry and both workers
up. Each part fits well inside the 16 GiB of the runner, and the figures are
lower than the 1.6 and 2.2 GiB that the lab was planned for.

```bash
kubectl get pods -A --no-headers --field-selector=status.phase=Running -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,READY:.status.containerStatuses[0].ready | grep -E '^p12-14'
echo "node container memory at the 24-user plateau, 2 engines, KEDA, adapter and Prometheus up: $(cat ramp-stats.txt)"
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' p12-14-a-control-plane
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
p12-14-adapter       prometheus-adapter-785fd987fb-lfzr4                true
p12-14-infer         front-7cb8f5b9d-74gdg                              true
p12-14-infer         prom-575489447d-zdzpv                              true
p12-14-infer         sim-hpa-86bb7fddf-v5ktf                            true
p12-14-keda          keda-admission-webhooks-5d7f56c58c-7rqzl           true
p12-14-keda          keda-operator-7c967788cb-j2mzn                     true
p12-14-keda          keda-operator-metrics-apiserver-64795d6889-mtpx8   true
node container memory at the 24-user plateau, 2 engines, KEDA, adapter and Prometheus up: 1.034GiB / 15.61GiB
```

<!-- gate: output -->
```text
NAME                     CPU %     MEM USAGE / LIMIT
p12-14-a-control-plane   10.13%    963MiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=252
full avg10=0.00 avg60=0.00 avg300=0.00 total=44
```

The node container used 1.034 GiB at the plateau and 963 MiB at the end
of Part A. Part B's reading, taken with the registry and both workers up,
is below. The lab's runner showed `some avg60=0.00` in both parts, so there
was no memory pressure to report.

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' p12-14-b-control-plane p12-14-b-worker p12-14-b-worker2 p12-14-registry
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
NAME                     CPU %     MEM USAGE / LIMIT
p12-14-b-control-plane   7.90%     575.9MiB / 15.61GiB
p12-14-b-worker          1.12%     131.4MiB / 15.61GiB
p12-14-b-worker2         1.66%     138.4MiB / 15.61GiB
p12-14-registry          0.01%     21.8MiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=1079
full avg10=0.00 avg60=0.00 avg300=0.00 total=251
```

Part B's control plane used 575.9 MiB, its two workers 131.4 MiB and 138.4 MiB,
and the registry 21.8 MiB. The `docker stats` figures do not include the
page cache that the 320 MiB image occupies on a node. This chapter gives no
number for that cache.

### Cleanup

Both clusters and the registry container are removed, in steps 9 and 17.
Part A's cluster goes first, as the last command of step 9.

```bash
kind delete cluster --name p12-14-a
```

<!-- gate: output -->
```text
Deleting cluster "p12-14-a" ...
Deleted nodes: ["p12-14-a-control-plane"]
```

Part B's teardown removes the cluster, then the registry container, then
counts the clusters left with the `p12-14` prefix. A count of `0` means
nothing from this chapter is still running.

```bash
kind delete cluster --name p12-14-b
docker rm -f p12-14-registry
kind get clusters 2>/dev/null | grep -c '^p12-14' || true
```

<!-- gate: output -->
```text
Deleting cluster "p12-14-b" ...
Deleted nodes: ["p12-14-b-control-plane" "p12-14-b-worker2" "p12-14-b-worker"]
p12-14-registry
0

checks failed: 0
the lab ran for 14 minutes
```

## Cited, not run

This chapter's lab runs on one kind cluster and a local registry. A real GPU
platform has parts the lab does not touch. Each part below is cited to its
source. None of them was run, so the lab's numbers do not describe them.

- **GPU nodes and node provisioning.** A real GPU pool grows and shrinks under
  a node provisioner such as Karpenter or the Cluster Autoscaler. The lab's
  Part B cluster has two workers and no provisioner. Chapter
  [06.06][c0606] covers node provisioning and the Cluster Autoscaler.
- **KEDA HTTP add-on.** An interceptor holds an HTTP request while the workload
  scales up from zero. The latest release is [v0.16.1][httpaddon]. Cited, not
  run.
- **Knative scale to zero.** `scale-to-zero-grace-period` (30 s by default) is
  how long the system waits for the scale-from-zero machinery to be in the
  request path before it removes the last replica. How long the last replica
  stays after traffic ends is set by `scale-to-zero-pod-retention-period`
  ([Knative scale to zero][knative]). Step 4 of [12.06][c12-06-kserve] shows
  the `InferenceService` that uses this.
- **Spegel, Dragonfly and Fluid.** Each one moves image or data bytes closer
  to the node that needs them. Spegel is "a stateless cluster local OCI
  registry mirror that enables nodes to bypass upstream registries by pulling
  from other nodes in the cluster" ([Spegel overview][spegel]). Dragonfly is
  "efficient, stable, and secure data distribution and acceleration powered by
  P2P technology" ([Dragonfly docs][dragonfly]). Fluid is a CNCF incubating
  project for dataset abstraction and distributed-cache acceleration
  ([Fluid docs][fluid]).
- **The weights as an OCI artifact.** The image volumes page's example mounts
  an OCI artifact, such as a weights bundle pushed with a tool like oras
  ([image volumes][imagevol]). The lab uses a container image with one layer
  instead.
- **Weights over a wide-area network.** The lab's registry is on localhost
  port 5001, on the same host as the cluster. A registry across a wide-area
  link is slower, and this chapter gives no number for it. Measure the link
  before you size a warm-up.
- **HPA scale to zero on an Object metric.** Scale to zero sits behind the
  HPAScaleToZero gate, which is enabled by default. It graduates to beta in
  v1.37 ([Kubernetes v1.37 release][v137]). The lab's HPA keeps
  `minReplicas: 1`. Chapter [06.04][c0604], section 7, covers HPA behaviour on
  1.37, including scale to zero.
- **A real engine's load time and compile cache.** The lab's engine is the
  llm-d simulator. Its `startup-duration` keeps the engine not ready for that
  long, to imitate model loading ([simulator configuration][simcfg]). A real
  engine's load time depends on its model and hardware, and its compile cache
  is a separate cost. Chapter [12.13][c1213] runs a real vLLM on CPU, and its
  numbers are not the ones in this chapter.
- **TTFT as a scaling signal.** The lab scales on queue depth and in-flight
  requests, not on time to first token. A latency signal rises only after the
  queue has built, so it reacts later. Check the metric names in the simulator
  configuration page before you wire one in.

## How it works under the hood

### The HPA and KEDA on one Deployment

A ScaledObject is KEDA's object for scaling a workload from a trigger. KEDA
does two jobs. It scales between 0 and 1 and back down to 0 itself. It also
creates an HPA, named `keda-hpa-<name>`, and that HPA does 1 to N
([ScaledObject spec][scaledobject]). The cooldown period, 300 s by default,
applies only when KEDA scales to zero.

Two controllers that both write `spec.replicas` on one Deployment fight. Each
one reads its own target and writes its own answer, and the last write wins.
So never put a ScaledObject and a separate HPA on one Deployment. The lab uses
two Deployments for this reason:

- `sim-hpa` is scaled by a plain HPA on an Object metric. The metric comes
  from the prometheus-adapter, which serves `custom.metrics.k8s.io`.
- `sim-keda` is scaled by a ScaledObject. KEDA serves `external.metrics.k8s.io`
  and reads Prometheus through its triggers.

Only one provider can serve an aggregated API group version. The lab shows
the two groups on two providers with `kubectl get apiservice`. Each provider
answers for the group it owns, and neither answers for the other's group.

### Why the herd is per node

An image volume is pulled the way a container image is. The kubelet resolves
the volume's `reference` with the same rules as `image` on a container, pulls
it, and mounts the result where the Pod asks ([image volumes][imagevol]). The
runtime has to support the feature.

The lab saw the cost per node and not per Pod: three Pods on a node cost one
pull's bytes and requests. Two pieces of code are the likely reason. The
kubelet serializes pulls by default ([kubelet config types][kubelettypes]), so
the later Pods find the content already on the node. containerd's content
store makes a second fetch of the same blob wait for the first
([containerd content helpers][containerdhelpers]), which matters only when
pulls run in parallel, and the lab did not test that. [The thundering herd,
sized][herd] gives the lines, and Part B, 2 gives the registry's counts: 3
requests for one pull and for three Pods, and 6 requests for two nodes.

## Production notes

> **In production:** a front or gateway at zero is a component you operate.
> The KEDA HTTP add-on and Knative put a component in the request path to hold
> requests while the workload comes up. That component needs replicas, alerts
> and rights of its own. Treat it as part of the serving path, not as glue.

> **In production:** set `maxReplicaCount` and a quota first. An autoscaler
> climbs to its ceiling under load or a flood. Put the ceiling inside the
> namespace ResourceQuota, so the largest number of engines is one you chose.
> The lab uses 4 for the ScaledObject and 6 for the HPA.

> **In production:** fallback replicas are a capacity decision. The lab's
> fallback holds 3 replicas when Prometheus is down, whatever the load. Those
> are three engines you pay for during the outage, so write the number down
> and approve it with the team that owns the budget.

> **In production:** per-node pull times differ from the runner. The lab's
> pull numbers come from one runner with a local registry. A node in your
> cluster pulls from your registry, over your network. Measure once on that
> node and size the warm-up from that measurement.

> **In production:** Prometheus must be highly available. The KEDA triggers and
> the adapter both read Prometheus. When it goes down, the ScaledObject falls
> back and the HPA stops scaling. See [06.08][c0608].

> **In production:** keep the namespace restricted. Pod Security labels the
> engine namespace at `restricted`, as set out in [05.02][c0502]. Only the team
> that owns the scaling writes the HPA and ScaledObject. No workload
> ServiceAccount should hold rights on them, as [06.04][c0604] sets out.

> **In production:** pin weights by digest. A tag can be moved to other bytes.
> A digest names one set of bytes. Mount the weights `readOnly`, so the engine
> cannot write into the model it serves. The Quick Reference shows both.

> **In production:** run a pre-pull DaemonSet at low priority. It fills each
> node's cache before the engine Pods need the weights, so the first engine
> Pod on that node does not wait for the pull. A low priority lets it yield to
> engine Pods when a node runs short.

## Quick Reference

HPA on an Object metric, the spec only. Apply it inside a full HPA manifest
with `apiVersion` and `metadata`. The engine's name goes in `<engine>`:

```yaml
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: <engine>}
  minReplicas: 1
  maxReplicas: 6                    # set it; the quota must cover it
  metrics:
    - type: Object
      object:
        describedObject: {apiVersion: v1, kind: Service, name: <engine>}
        metric: {name: vllm_num_requests_waiting}
        target: {type: AverageValue, averageValue: "2"}
```

ScaledObject with a fallback and an activation threshold, the spec only. KEDA
creates the HPA for it, so do not add an HPA to the same Deployment. At zero
there is no engine, so the engine's own queue cannot wake it. The first
trigger reads something that stays up, the front or gateway that holds
requests, and the engine queue is the second. `activationThreshold` applies
to each trigger on its own:

```yaml
spec:
  scaleTargetRef: {name: <engine>}
  minReplicaCount: 0                # KEDA does 0 to 1 and 1 to 0
  maxReplicaCount: 4                # the ceiling; the quota must cover it
  cooldownPeriod: 300               # the default; applies at scale to zero
  fallback: {failureThreshold: 3, replicas: 3}   # a capacity decision
  triggers:
    - type: prometheus              # 1: exists at zero, wakes the engine
      metadata:
        serverAddress: http://prom.<ns>.svc:9090   # in-cluster Prometheus
        query: sum(front_inflight_requests) or vector(0)
        threshold: "4"              # one replica per 4 requests in flight
        activationThreshold: "0"    # activates only when the value is above 0
    - type: prometheus              # 2: the engines' queue, 1 to N
      metadata:
        serverAddress: http://prom.<ns>.svc:9090
        query: sum(vllm:num_requests_waiting{job="<engine>"}) or vector(0)
        threshold: "2"
        activationThreshold: "0"
```

Image volume for the weights, the Pod spec only. The rest of the Pod carries
the baseline from [01.01][b0101]:

```yaml
spec:
  containers:
    - name: engine
      volumeMounts:
        - name: weights
          mountPath: /weights
          readOnly: true
  volumes:
    - name: weights
      image:
        reference: <registry>/<weights>@sha256:<digest>   # tag in a comment
        pullPolicy: IfNotPresent
```

Startup probe sizing. Measure the time to Ready once, with a generous probe.
Then set `periodSeconds` and `failureThreshold` so the budget is at least twice
that time, rounded up to whole periods. The lab measured 25.330 s and used 5 s
with 11 failures, a 55 s budget. This rule is the chapter's, not Kubernetes's:

```yaml
spec:
  containers:
    - name: engine
      startupProbe:
        httpGet: {path: /health, port: 8000}
        periodSeconds: 5
        failureThreshold: 11        # budget 55 s, above 2 x 25.330 s measured
```

Commands. Each one is copied from the lab's transcript:

```bash
# Which provider serves each metrics API
kubectl get apiservice v1beta1.external.metrics.k8s.io v1beta1.custom.metrics.k8s.io -o custom-columns=NAME:.metadata.name,SERVICE:.spec.service.namespace,AVAILABLE:.status.conditions[0].status

# The ScaledObject, its activity and its fallback
kubectl -n p12-14-infer get scaledobject sim-keda

# The HPA's conditions, such as ScalingActive
kubectl -n p12-14-infer get hpa sim-hpa -o jsonpath='{range .status.conditions[*]}{.type}{" "}{.status}{" "}{.reason}{"\n"}{end}'

# The weights image on a worker
docker exec p12-14-b-worker2 crictl images 2>/dev/null | grep -E 'IMAGE|weights'

# A probe kill, from the Pod's events
kubectl -n p12-14-weights get events --field-selector involvedObject.name=guess -o custom-columns=REASON:.reason,MESSAGE:.message --no-headers | grep -E 'Unhealthy|Killing'
```

On your own node, `crictl images` runs on the node, and the Pod's events show
the `Pulled ... in` line for a pull.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise;
> the answer is the check.

1. **An HPA on CPU does not scale up while a queue builds on an engine. Why does
   a CPU target miss the queue?**
    <details><summary>Show answer</summary>

    A resource target watches how much of a resource is used. It does not count
    requests that wait for a slot. In the 12.13 sweep at 8 users, 4 requests ran
    and 4 waited while the KV cache read 0.125, so the queue formed with the
    cache 87.5 percent free. The lab does not report engine CPU, so this is an
    argument and not a measurement. The queue is the signal the lab uses:
    `vllm_num_requests_waiting` for the HPA, and the engines' waiting count for
    the ScaledObject. Scale on the signal that shows the backlog.

    </details>

2. **Both the adapter and KEDA serve metrics to autoscaling. Which API group
   does each one serve, and what happens if two providers claim one group?**
    <details><summary>Show answer</summary>

    The prometheus-adapter serves `custom.metrics.k8s.io`, which the HPA's Object
    metric reads. KEDA serves `external.metrics.k8s.io`, which its ScaledObject
    triggers feed. An aggregated API group version has one provider. The lab
    checks this with `kubectl get apiservice`, which shows the service that
    answers each group.

    </details>

3. **A request reaches the front when no engine runs. What does it wait for?**
    <details><summary>Show answer</summary>

    It waits for the scale from zero to finish, then for the engine to report
    ready. The lab measured the first request at 20,270 ms, with the replica
    present at about +7 s and Ready at about +17 s. The engine's
    `startup-duration` of 10 s is inside that wait. The second request took
    631 ms, because the engine was already running.

    </details>

4. **Three engine Pods start on one node. Why does the node pull the weights
   once?**
    <details><summary>Show answer</summary>

    The kubelet pulls one image at a time by default, so the later Pods find the
    content already on the node. If pulls ran in parallel, containerd's content
    store would make a second fetch of the same blob wait for the first, but the
    lab did not test that. The lab measured three Pods on one node at
    3,390 ms and 335,646,909 bytes in 3 requests, which is the same request
    count as one pull.

    </details>

5. **Twenty nodes each pull a 15,231,233,024-byte weights image at once, through
   a registry link of 125,000,000 bytes per second. How long does the link
   take to move all of it?** Assumption, not measured: one layer of that size,
   all 20 nodes pulling at once, and a shared link at 125,000,000 bytes per
   second (1 Gbit/s).
    <details><summary>Show answer</summary>

    Total bytes: 20 x 15,231,233,024 = 304,624,660,480.
    Time: 304,624,660,480 / 125,000,000 = 2,436.997 s, which rounds to 2,437 s,
    about 41 minutes. This is the link's floor under the assumptions above. A
    real pull also has per-node overhead and a registry that may be slower
    than the link. A pre-pull on each node moves that cost out of the scale-out
    path.

    </details>

6. **A guessed startup probe allows 3 s. The sized probe allows 55 s. What
   does each one do with an engine that takes 25 s to become Ready?**
    <details><summary>Show answer</summary>

    The 3 s probe kills the container before it can serve. The lab's guess
    (period 1 s, 3 failures) restarted the container once, with events "Startup
    probe failed" and "Killing". The sized probe (period 5 s, 11 failures) gives
    a 55 s budget, more than the 25 s measured, and the lab's Pod started with
    no restart. A probe is a budget. Size it from a measurement, not from a
    guess.

    </details>

7. **Security: why pin the weights by digest and mount them `readOnly`, and what
   does a fallback of 3 replicas do during an outage?**
    <details><summary>Show answer</summary>

    A tag can be moved to other bytes, so a tag can change the model under
    you. A digest names one set of bytes, and the kubelet fetches exactly that
    content. A `readOnly` mount means a compromised engine cannot write into
    the weights it serves to other Pods. During an outage, the fallback holds
    3 replicas whatever the load, so you pay for three engines while metrics
    are gone. In the lab, one of the three was ready at the time of the read.
    Set the fallback as a budget decision, not as a default.

    </details>

## Further reading

- [Horizontal Pod Autoscaling][hpa], kubernetes.io
- [Image volumes][imagevol], kubernetes.io
- [Startup probes][probes], kubernetes.io
- [ScaledObject specification][scaledobject], KEDA 2.21
- [Scaling jobs][scalingjobs], KEDA 2.21
- [prometheus-adapter][adapter], the repository
- [containerd][containerd], the runtime
- [Spegel][spegel], a cluster-local registry mirror
- [Dragonfly][dragonfly], P2P data distribution
- [Fluid][fluid], dataset caching
- [KEDA HTTP add-on][httpaddon], the repository
- [Knative scale to zero][knative], Knative docs
- [Simulator configuration][simcfg], llm-d-inference-sim v1.1.0

[c12-13]: 13-operating-an-inference-engine.md
[c06-04]: ../06-production-readiness/04-autoscaling.md
[c06-06]: ../06-production-readiness/06-capacity-and-cost.md
[c04-03]: ../04-scheduling/03-priority-and-preemption.md
[c12-06]: 06-model-serving-and-inference.md
[b0101]: ../01-core-workloads/01-pods.md#baseline
[c09-01]: ../09-end-to-end-bookstore/01-bookstore-end-to-end.md
[rc]: https://raw.githubusercontent.com/kubernetes/kubernetes/v1.37.0/pkg/controller/podautoscaler/replica_calculator.go
[keda-so]: https://keda.sh/docs/2.21/reference/scaledobject-spec/
[hpa]: https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/
[probes]: https://kubernetes.io/docs/concepts/configuration/liveness-readiness-startup-probes/
[c12-15]: 15-inference-routing-and-multi-host-serving.md
[c12-06-ceiling]: 06-model-serving-and-inference.md#3-the-cost-ceiling-a-quota-and-a-request-cap
[c12-06-kserve]: 06-model-serving-and-inference.md#4-the-kserve-inferenceservice-pinned-and-checked-from-its-crd
[c12-09]: 09-securing-llm-serving-and-model-supply-chain.md
[headroom]: ../06-production-readiness/06-capacity-and-cost.md#6-headroom-for-fast-scale-up
[iv]: https://kubernetes.io/docs/tasks/configure-pod-container/image-volumes/
[psv]: https://raw.githubusercontent.com/kubernetes/kubernetes/v1.37.0/staging/src/k8s.io/pod-security-admission/policy/check_restrictedVolumes.go
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[c12-16]: 16-sharing-a-gpu-fleet.md
[ev1213]: ../examples/security-lab/evidence/12-13.txt
[s607]: ../06-production-readiness/04-autoscaling.md#7-hpa-behaviour-on-137-tolerance-windows-scale-to-zero
[s605]: ../06-production-readiness/04-autoscaling.md#5-serve-a-prometheus-query-to-the-hpa
[s606]: ../06-production-readiness/04-autoscaling.md#6-kedas-prometheus-scaler
[keda-prom]: https://keda.sh/docs/2.21/scalers/prometheus/
[keda-deploy]: https://keda.sh/docs/2.21/concepts/scaling-deployments/
[keda-spec]: https://keda.sh/docs/2.21/reference/scaledobject-spec/
[http-addon]: https://github.com/kedacore/http-add-on
[sim-config]: https://raw.githubusercontent.com/llm-d/llm-d-inference-sim/v1.1.0/docs/configuration.md
[keda-jobs]: https://keda.sh/docs/2.21/concepts/scaling-jobs/
[ivtype]: https://raw.githubusercontent.com/kubernetes/kubernetes/v1.37.0/staging/src/k8s.io/api/core/v1/types.go
[spegel]: https://spegel.dev/docs/overview/
[dragonfly]: https://d7y.io/docs/
[fluid]: https://fluid-cloudnative.github.io/
[kubelettypes]: https://raw.githubusercontent.com/kubernetes/kubernetes/v1.37.0/staging/src/k8s.io/kubelet/config/v1beta1/types.go
[s4r1]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49638858781
[lab]: ../examples/security-lab/labs/12-14.sh
[ev1214]: ../examples/security-lab/evidence/12-14.txt
[kind-cfg]: ../examples/security-lab/kind/cluster-restricted-default.yaml
[c00-07]: ../00-foundations/07-local-cluster-setup.md
[hpa-ref]: https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/
[c-06-06]: ../06-production-readiness/06-capacity-and-cost.md#closed-and-open-models
[kind-reg]: https://kind.sigs.k8s.io/docs/user/local-registry/
[c0606]: ../06-production-readiness/06-capacity-and-cost.md
[httpaddon]: https://github.com/kedacore/http-add-on
[knative]: https://knative.dev/docs/serving/autoscaling/scale-to-zero/
[imagevol]: https://kubernetes.io/docs/tasks/configure-pod-container/image-volumes/
[v137]: https://kubernetes.io/blog/2026/08/26/kubernetes-v1-37-release/
[c0604]: ../06-production-readiness/04-autoscaling.md
[simcfg]: https://raw.githubusercontent.com/llm-d/llm-d-inference-sim/v1.1.0/docs/configuration.md
[c1213]: 13-operating-an-inference-engine.md
[scaledobject]: https://keda.sh/docs/2.21/reference/scaledobject-spec/
[containerdhelpers]: https://raw.githubusercontent.com/containerd/containerd/v2.3.4/core/content/helpers.go
[c0608]: ../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md
[c0502]: ../05-security/02-pod-security.md
[scalingjobs]: https://keda.sh/docs/2.21/concepts/scaling-jobs/
[adapter]: https://github.com/kubernetes-sigs/prometheus-adapter
[containerd]: https://containerd.io/
[herd]: #the-thundering-herd-sized
