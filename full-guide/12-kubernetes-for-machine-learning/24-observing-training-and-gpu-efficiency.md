# Observing training and GPU efficiency: step time, stragglers, hangs and idle GPUs

> A training job that is slow or stuck rarely says so. This chapter shows how
> to read step time per rank, how to tell a slow node, a slow network, a
> starved loader and a hang apart, and what the watching itself must not
> expose.

**Estimated time:** ~50 min read · ~15 min hands-on (the lab is scripted; the
runner job took 13 minutes)

**Prerequisites:**

- [12.12][c1212]: the torch CPU image, the DCGM series and the stub exporter
- [12.21][c1221]: training goodput and the Young and Daly interval
- [12.22][c1222]: MFU and the collectives
- [12.13][c1213]: request goodput, which this chapter only keeps apart from
  training goodput
- [06.01][c0601]: metric names and cardinality
- [06.08][c0608]: alerting and recording rules

**You'll know after this:**

- read a step time as data, compute and communicate, per rank
- say which shape a set of per-rank numbers points to: a slow node, a slow
  network, a starved loader (on every rank or on one), or a hang
- name the control for each threat this kind of watching adds
- say why a counter that stops on every rank is a hang and not a slow rank,
  and why a hang that keeps its metrics thread alive leaves no alert that
  names a rank
- read a promtool unit test, and say why a job with no ranks left needs an
  alert of its own
- say what a GPU utilisation figure measures, and which fields say more
- say what the allocated-but-idle rule joins, and why a GPU that no Pod
  holds does not fire it
- say what the lab could not show: a real GPU, NCCL and a real fabric

<!-- tags: ml, training, observability, prometheus, gpu, stragglers, dcgm,
promtool -->

## Why this exists

This chapter's lab runs on a CPU. Three gloo ranks run in the torch
2.15.0+cpu image that [12.12][c1212] builds, with numpy installed the way
[12.21][c1221] installs it, inside a kind cluster. The GPU series come from
the stub DCGM exporter of [12.12][c1212], not from a GPU. The faults are real:
a CPU limit lowered on a running Pod, a netem delay on a host-side veth, a
SIGSTOP on one rank. The lab script is
[examples/security-lab/labs/12-24.sh](../examples/security-lab/labs/12-24.sh).
The DCGM profiling fields and the NCCL watchdog are cited to their upstream
sources and listed under Cited, not run. GPU memory failures (`OOMKilled`,
CUDA out of memory, a KV cache that cannot be allocated) are
[12.17][c1217-oom]'s.

A synchronous training job runs one step at a time on every rank. Each rank
computes its share of the gradients, then all ranks take part in an all-reduce
that finishes only when the slowest rank has joined. A single slow rank, a slow
link or a stalled process therefore shows up on all of them. The operator's
question is not whether the job is slow. It is which rank, which phase, and
since when.

The usual signals mislead when read alone. GPU utilisation is the share of
time that one or more kernels ran during the sample, according to the
[NVML utilization structure][nvml]. It does not say how much of the GPU the
kernels used. An inference from that definition: a kernel that waits inside a
collective still counts as busy. So this chapter reads the job as step time
split into phases, plus a count of finished steps.

Nothing in `kubectl get pods` shows a hang: in lab step 15 the stopped rank
still reads `Running` after the gloo timeout. Every wasted minute is a minute
of GPU time ([12.08][c1208] covers the cost side), so the signal has to come
from the job's own metrics.

When one rank stops, the others wait. PyTorch's default timeout for
`init_process_group` is 10 minutes for NCCL and 30 minutes for other backends,
per the [distributed documentation][pt-dist], and a longer timeout does not fix
the usual cause: the [Flight Recorder write-up][fr] reports that most watchdog
timeouts at Meta were collective desync, and lists CPU-side stalls such as data
loading as a cause of timeouts on the other ranks. A starved loader and a hang
therefore end in the same alert. The lab sets its gloo timeout to 150 s.

## Mental model

Every training step has three phases on each rank. The data phase reads and
prepares the batch. The compute phase runs the forward and backward pass. The
communicate phase is the all-reduce that sums gradients across ranks. In a
synchronous job every rank has the same step time, because the all-reduce waits
for the slowest one. The step time cannot tell you which rank is at fault. The
split of that time, per rank, can.

Read the phases per rank, and match the shape to a cause:

- **Slow node.** One rank has a large compute phase. The others have a large
  communicate phase, because they wait for it. The rank with slow compute is
  the straggler.
- **Slow network.** The collective is slow on every rank, and compute is about
  the same everywhere. Communicate grows on all ranks.
- **Starved loader.** The data phase grows. If it grows on every rank, the
  whole job is fed too slowly. If it grows on one rank only, that rank has a
  slow loader and looks like a straggler in data, while the others wait in
  communicate, so the communicate share alone would point at the network.
- **Hang.** The step counter stops on every rank. No phase is large, because
  nothing moves.

The lab's slow-node run shows the first shape: rank 1's compute went from
0.079 to 0.226 s per step, about 3.8 times its peers' 0.06 s, and the other
ranks' communicate share rose to about 0.77. The peers' own compute fell from
0.079 to 0.06 s. That is an inference, not a measurement: the node has 4 vCPUs,
and rank 1, throttled to 250m, stopped competing with its peers for them
(see [Telling the faults apart](#telling-the-faults-apart)).

These phases are timed with host clocks on a CPU in the lab. On a GPU the
timers and the overlap of communication with compute change what each phase
means (see [The GPU forms of the same faults](#the-gpu-forms-of-the-same-faults)).

Goodput and MFU are defined in [12.21][c1221] and [12.22][c1222] and are not
repeated here.

A hang is the simplest shape to read and the most dangerous to miss. Steps per
second fall to zero on every rank at once. `TrainNoProgress` covers that
counter, `TrainRankMissing` covers some ranks that stop reporting and
`TrainJobGone` covers all of them. None needs a phase breakdown to fire.

## Threats and controls

The threats here belong to watching a job, not to the job's containers. Each
row is a way the watching can become the weak point.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| Any Pod can read the metrics port on each rank | Both namespaces are `restricted` and under default-deny. The one allow is the scrape path from Prometheus to the rank port (lab step 5). Step 8 shows the denial: a Pod of the same namespace, outside the training group, with its own egress allowed, times out on `:9100` | [02.06][c0206] |
| Prometheus accepts connections from any Pod | Its policy has no ingress rule. The lab reaches it with `kubectl port-forward`, which runs inside the Pod's own network namespace and is not filtered by the policy | [02.06][c0206] |
| A workload that runs as the `default` ServiceAccount inherits whatever is bound to it | The ranks and the GPU Pods run as a ServiceAccount `train` with no token (step 5) | [01.01](../01-core-workloads/01-pods.md#baseline) |
| A Pod is given `NET_ADMIN` so it can inject network faults | Faults run from the node, not from a Pod. Pod capabilities stay empty (`drop: ["ALL"]`), and lab step 11 prints them. `docker exec` on a node runs as root on that machine, so the node is the boundary | [19.03][c1903] |
| Unbounded labels exhaust Prometheus | Rank and phase are the only labels the script adds to the step series; Prometheus adds `job`, `instance` and the pod name, all bounded by the number of ranks. No Pod UID, step number or batch ID | [06.01][c0601] |
| A silent hang looks like an idle job | `TrainNoProgress`, `TrainRankMissing` and `TrainJobGone` alert on counters that stop or vanish. The gloo or NCCL timeout, and a Job deadline, then end the job | [12.21][c1221] |
| Flight Recorder dumps hold call stacks and tensor sizes | The [write-up][fr] says each dump records collective type, input and output dtype and size, and the call stack. Treat dumps as sensitive: keep them on a volume the job owns, out of logs and issue trackers, and delete them when the investigation ends | [Flight Recorder write-up][fr] |
| A control file shared by the ranks lets one Pod slow its peers | Lab only. Lab step 12 writes a control file on the checkpoint volume so the lab can slow every rank's loader. A real job must not share a file like this | Not a pattern to copy |

## Diagram

```mermaid
flowchart LR
  subgraph job["p12-24-train (restricted)"]
    r0["rank 0 :9100"]
    r1["rank 1 :9100"]
    r2["rank 2 :9100"]
  end
  subgraph obs["p12-24-obs (restricted)"]
    prom["Prometheus, rules"]
    ksm["kube-state-metrics"]
    stub["stub DCGM exporter"]
  end
  r0 --> prom
  r1 --> prom
  r2 --> prom
  ksm --> prom
  stub --> prom
  prom --> alerts["alerts"] --> act["operator action"]
```

## What a training job exports

The lab's training script is
[`train.py`](../examples/bookstore/ml/observed-train/train.py), in the
`observed-train` directory. It runs a training loop on CPU and serves its own
metrics from a thread in the same process, with the standard library's HTTP
server and no client library, so the hash-pinned image needs nothing new.
Nothing in the job pushes to Prometheus. Prometheus comes to the job and reads
it.

One consequence is easy to over-read. A process stopped with SIGSTOP stops its
metrics thread too, so its scrape fails, but a real hang inside a collective
leaves the thread alive. The hang rules below do not rely on a failed scrape
(see [No progress](#no-progress-the-hang)).

### The metrics, one reason each

Every series carries a `rank` label, and Prometheus adds `job`, `instance` and
the `pod` label from the relabel rule below, all bounded by the number of
ranks. The script itself adds only `rank` and `phase`: a Pod UID, a step number or a batch ID as a label
gets a new series for every value, and Prometheus holds them all in memory
([06.01][c0601] covers why cardinality is the failure mode). The script
exports these names:

- `train_step_seconds`, a histogram of the wall time of each step. The median
  step time comes from its buckets.
- `train_steps_total`, the step counter. Its rate is steps per second. A rank
  whose counter stops moving has stopped making progress.
- `train_step` and `train_samples_total`, the step number and the samples
  seen. The MFU rule reads the rate of the samples.
- `train_phase_seconds_total{phase}`, the seconds spent in each phase of a
  step: `data`, `compute` and `communicate`. Most of the rules compare these.
- `train_world_size`, the number of ranks the job was started with. The
  missing-rank rules need it to know how many ranks to expect.
- `train_checkpoint_interval_seconds`, the interval the job checkpoints at,
  and `train_checkpoint_last_success_timestamp_seconds` and
  `train_checkpoint_seconds`, the Unix time of the last finished checkpoint
  and how long it took. Only rank 0 writes checkpoints, so only rank 0
  exports the last two.
- `train_flops_per_sample`, 6 times the parameter count (the count of
  [12.22][c1222]), and `train_peak_flops_per_second`, the peak rate of the
  rank. On the lab's CPU the peak is measured with a matrix multiply when the
  rank starts, so it is a stand-in and not a GPU's datasheet peak.
- `train_reference_step_seconds`, the median step time of steps 20 to 119,
  taken as the healthy step time. Goodput is measured against it.

### One Prometheus, every rank

The ranks run behind a headless Service named `train`, and each Pod sets
`hostname` and `subdomain`, so each rank has its own DNS name. Prometheus
finds them with `dns_sd_configs`, one name per rank, and copies the Pod's
name out of `__meta_dns_name` into a `pod` label. `up` carries no `rank`
label of its own, so without that relabel an alert on a failed scrape could
not say which rank. The scrape interval is 5 s. This is the scrape job, as a
fragment of `prometheus.yml`:

```yaml
scrape_configs:
  - job_name: train
    dns_sd_configs:
      - names: [rank-0.train.p12-24-train.svc.cluster.local,
                rank-1.train.p12-24-train.svc.cluster.local,
                rank-2.train.p12-24-train.svc.cluster.local]
        type: A
        port: 9100
        refresh_interval: 5s
    relabel_configs:
      - source_labels: [__meta_dns_name]
        regex: '(rank-[0-9]+)\..*'
        target_label: pod
```

## Rules, each with a unit test

The rules live in `training-alerts.rules.yml`, next to their unit tests in
`training-alerts.test.yaml`. Prometheus loads the 16 rules in that file as two
groups: `train-signals` with 6 recording rules, and `train-alerts` with 10
alerts. The idle GPU rule is in its own file, `gpu-efficiency.rules.yml`,
with its test in `gpu-efficiency.test.yaml`. The expressions are in those
files, one comment above each.

The lab's windows are 30 s, so a test reaches a firing alert in about a
minute of fake time. A production job should use different values: scrape
every 15 s and average over 5 m windows. Hold the straggler, goodput and input
alerts for 5 to 10 minutes (`for`) before they fire, so one slow step or one
missed scrape does not page. `TrainNoProgress` is the exception, because it has
to fire before the process group timeout ends the job. The budget is that its
rate window plus its `for` must be less than the timeout minus the slack you
need to react. A 5 m window and a 5 to 10 minute hold fire after 10 to 15
minutes, which is after NCCL's 10-minute default has already ended the job. Give
`TrainNoProgress` its own shorter window and hold, for example `[2m]` and `for:
2m` against a 10-minute timeout, and keep every step shorter than the window.
Each alert here holds for 30 s.

| Alert | Fires when | Severity |
|---|---|---|
| `TrainRankScrapeFailing` | a rank's `up` is 0 | warning |
| `TrainRankMissing` | some ranks report, but fewer than `train_world_size` says | critical |
| `TrainJobGone` | no rank reports, though the job had ranks in the last 10 minutes | critical |
| `TrainStraggler` | a rank computes over 1.5 times the median per step | warning |
| `TrainInputStraggler` | one rank's data phase is over 3 times the median and over 50 ms per step | warning |
| `TrainCommunicationBound` | the median communicate share is over 0.5 and compute is even | warning |
| `TrainInputBound` | the median data share is over 0.4 | warning |
| `TrainNoProgress` | no rank's step counter moves | critical |
| `TrainCheckpointStale` | the newest checkpoint is over 3 intervals old | warning |
| `TrainGoodputLow` | training goodput is under 0.5 | warning |

### Recording rules first

The alerts read the recording rules, so they come first. Each name says what
the rule holds.

- `job_rank_phase:train_phase_seconds:rate30s` is the seconds per second that
  each rank spends in each phase. The share rule is built on it.
- `job_rank_phase:train_phase_share:ratio` is the share of each step spent in
  each phase, for each rank. The three shares of a rank add up to 1.
- `job_rank:train_compute_seconds_per_step:ratio` and
  `job_rank:train_data_seconds_per_step:ratio` are the compute and data
  seconds per step, for each rank.
- `job:train_goodput:ratio` is steps per second times the healthy step time:
  [training goodput][c1221-goodput] against that reference, not the request
  goodput of [12.13][c1213].
- `job:train_mfu:ratio` is the achieved FLOP/s of the ranks over their peak.
  On the lab's CPU the peak is a stand-in ([MFU][c1222-mfu]).

### A straggler

`TrainStraggler` divides each rank's compute seconds per step by the median
of the job's ranks, and fires above 1.5. It does not compare step times,
because in a synchronous job every rank's step time is the same. It compares
the compute phase, where a slow rank shows. The straggler drags a mean toward
itself, and with three ranks the median is still a healthy rank, so the ratio
is the slow rank's slowdown. With two ranks the median is the mean of the
two, and a rank has to compute more than three times as long as its peer to
pass 1.5. The rule needs at least three ranks to be useful.

The unit test builds this case from series that promtool writes out. A sample
arrives every 5 s and the fault starts at 60 s, after 12 samples. Each rank
finishes 50 steps per sample until then and 16.6 after
(`'0+50x12 616.6+16.6x86'` for `train_steps_total`). In the same samples rank
0 adds 0.83 s of compute and rank 1 adds 4.15 s (`'0+2.5x12 30.83+0.83x86'`
and `'0+2.5x12 34.15+4.15x86'`): 0.05 and 0.25 s per step, a ratio of 5. At 70
s the rule has not yet held for its 30 s, so the test expects no alert. At 2
minutes it fires, for rank 1 only. In `input_series`, `a+bxn` starts at `a`
and adds `b` for `n` steps, `_` is a missing sample and `stale` is a stale
marker ([unit testing guide][promtool-unit]).

### A missing rank, and a missing job

`TrainRankMissing` counts the ranks that report `train_steps_total` and
compares the count with the largest `train_world_size` of the last 10
minutes. `TrainRankScrapeFailing` is the sibling: the target exists and does
not answer. One alert names the rank whose scrape fails, the other says how
many are gone.

`TrainRankMissing` has a blind spot. When no rank reports, `count by (job)`
has no series to compare, so the expression returns nothing and the alert
stays quiet. `TrainNoProgress` shares it, because a rate over absent series is
absent too. A job that dies completely, or whose Pods are deleted, would be
quieter than one that hangs. `TrainJobGone` closes the gap: it takes the
largest world size of the last 10 minutes and keeps it `unless` some rank
still reports a step counter. Its unit test ends all three ranks' series with
`stale` and expects `TrainJobGone` to fire while `TrainRankMissing` and
`TrainNoProgress` stay silent. Step 15 shows the same on a real job. A job
that finishes normally trips `TrainJobGone` too, so route it with the job's
completion in mind ([06.08][c0608]).

The missing-rank test has to end a series with `stale` (`'0+50x12 stale'`).
Prometheus does not drop a series the moment it stops reporting: a query still
finds the last sample for the 5-minute staleness lookback, and promtool 3.16.0
behaved that way in the lab, so a series that simply ends proves nothing.

### Communication-bound and input-bound

Three alerts read the phase shares, and they tell apart a job that waits on
the network from a job that waits on its input.

`TrainCommunicationBound` fires when the median communicate share is above
0.5 and the compute spread, the slowest rank's compute per step over the
fastest rank's, is below 1.3. When every rank computes alike and all of them
wait in the all-reduce, no single rank is slow. A straggler also makes the
others wait, but then the compute times differ and this alert stays quiet.

`TrainInputBound` fires when the median data share is above 0.4: the loader
starves every rank. `TrainInputStraggler` covers a loader that is slow on one
rank only, such as a slow local disk or mount on one node. That rank's compute
is normal and its data phase is long, so `TrainStraggler` stays quiet, and the
median data share is small, so `TrainInputBound` stays quiet. The other ranks
wait in the all-reduce and compute alike, so `TrainCommunicationBound` fires
and points at the network, which is the wrong cause. The rule divides each
rank's data seconds per step by the median and also asks for more than 50 ms
per step (a lab value), so a tiny data phase that doubles does not page. Its
unit test asserts the part that misleads: `TrainCommunicationBound` fires too.
When both fire, read `TrainInputStraggler` first, and check which rank has the
lowest communicate share. The lab does not inject this fault; the unit test is
the proof.

A slow loader and a hang can look alike on the other ranks, because ranks
that wait for the stalled one may time out in the collective ([Flight
Recorder write-up][fr]). That is why the input and hang alerts read different
series.

### No progress: the hang

`TrainNoProgress` fires when the largest per-rank rate of `train_steps_total`
is 0, that is, when no rank finishes a step. A crawl is not a hang: the unit
test includes a counter that crawls and expects no alert. The rule reads only
the counters, so it fires whether or not the stopped rank still answers its
scrape. A hang has two shapes from outside:

- **The whole process freezes**, as SIGSTOP freezes it. The metrics thread
  stops too, the scrape of that rank fails, `up` goes to 0, and
  `TrainRankScrapeFailing` names the rank. The lab injects this one because
  it is easy to cause.
- **The process waits** inside a collective or on a stalled loader while its
  metrics thread runs. Every scrape succeeds and every rank's counters are
  flat. `TrainRankScrapeFailing` and `TrainRankMissing` stay quiet, so no
  alert names a rank. `TrainNoProgress` is the one that says the job is hung,
  and it names the job. `TrainGoodputLow` (the rate is 0, so goodput is 0) and
  `TrainCheckpointStale` (rank 0 stops checkpointing) follow it, each after its
  own window. The
  lab's counters change when a step ends, so they cannot show which phase a
  stuck rank is in. Find the rank from each rank's log and a stack dump, or
  from Flight Recorder on a GPU job.

Two blind spots belong to the rule as written. `TrainNoProgress` is a rate
equal to 0, so it also fires while the job starts, restores a checkpoint or
compiles, before the first step ends. Gate it on `train_step > 0`, or lengthen
`for` to cover the slowest start. The hold does not have to wait out the
timeout, but it has to outlast that start-up.

PyTorch's collective timeout is the backstop: 10 minutes for NCCL and 30
minutes for other backends ([PyTorch distributed docs][pt-dist]). The lab sets
a gloo timeout of 150 s so the job ends inside the run. The alert has to fire
well before the timeout, or it is only a report of what the timeout already
did. A Job's `activeDeadlineSeconds` is the outer bound when the timeout is
long or never raises. [12.21 Drill 5][c1221-drill5] runs the same SIGSTOP,
shows the same gloo errors and bounds the hang with a Job deadline, so this
chapter does not repeat the recovery. What is new here is the alerts that read
the hang.

### Checkpoint age, goodput and MFU

`TrainCheckpointStale` fires when the age of the newest checkpoint is more
than 3 times the exported interval. The lab's 20 s interval is a value chosen
so a short run can show the alert, which makes the threshold 60 s. The
interval of a real job comes from the Young and Daly formula
([12.21][c1221-interval]). A stale checkpoint and a wrong interval are
different faults, and this rule catches the first.

`TrainGoodputLow` fires when `job:train_goodput:ratio` is below 0.5. The
reference is the job's own median step time over steps 20 to 119, so a job
that is slow from step 0 reads goodput 1.0 and never alerts. In production take
the reference from a fleet baseline or from a previous run of the same job. MFU has a
recording rule and no alert: on the lab's CPU it is measured against a
stand-in peak, so read it as a check that the arithmetic works and as a number
that moves when the job slows ([12.22][c1222-mfu]).

The 10 cases of `training-alerts.test.yaml` cover the straggler, the network,
the input, the hang, the missing rank, the stale checkpoint, goodput, MFU, a
slow loader on one rank and a job that is gone. The second file holds one
idle GPU case. For the production side of the same alerts, see
[06.08][c0608].

## Telling the faults apart

When a training job slows down, several faults look alike from the top: the
job runs slower, goodput falls and a dashboard turns red. They differ in where
the time goes. The lab injects four of them into the three-rank job (a fifth,
a loader that is slow on one rank, is proven by a unit test only) and reads
the per-rank numbers that tell them apart. The commands and the captured
output are in the hands-on steps 10 to 15. This section reads the results.

The first table is the shape of each fault, per rank, from the lab run. A
dash means the lab did not print that number for that fault. Goodput and MFU
are defined in [12.21][c1221-goodput] and [12.22][c1222-mfu].

| Fault | Compute s per step (rank 0, 1, 2) | Communicate share (rank 0, 1, 2) | Data share (rank 0, 1, 2) |
|---|---|---|---|
| Healthy job (step 8) | 0.079, 0.079, 0.076 | 0.183, 0.187, 0.218 | 0.045, 0.045, 0.044 |
| Slow node (step 10) | 0.060, **0.226**, 0.061 | **0.768**, 0.131, **0.766** | 0.014, 0.052, 0.015 |
| Slow network (step 11) | 0.067, 0.066, 0.068 | **0.718, 0.722, 0.711** | 0.015, 0.015, 0.020 |
| Starved loader (step 12) | 0.079, 0.075, 0.074 | - | **0.685, 0.681, 0.681** |
| Hang (step 15) | - | - | - |

The second is how fast the job went and when each alert was first seen
firing, counted from the moment the fault went in. In steps 10 to 12 one poll
waits for the alert. In step 15 each alert has its own poller, started at the
stop, so the four times are independent.

| Fault | Steps per second | Goodput | Stand-in MFU | Alerts, seconds to first firing |
|---|---|---|---|---|
| Healthy job | 9.64, 9.68, 9.64 | 0.98 | 0.521 | none |
| Slow node | 3.6, 3.6, 3.64 | 0.367 | 0.194 | `TrainStraggler`, 50 s |
| Slow network | 3.96, 4, 3.96 | - | - | `TrainCommunicationBound`, 51 s |
| Starved loader | - | - | 0.178 | `TrainInputBound`, 55 s |
| Hang | 0, - (rank 1 does not answer), 0 | 0 | - | `TrainRankScrapeFailing`, 44 s; `TrainNoProgress`, 61 s; `TrainCheckpointStale`, 91 s; `TrainJobGone`, 195 s |

Each fault moves one of the shares, or stops the step counter altogether.
Reading the first table down a column is the whole method. A slow node moves
compute on one rank. A slow network moves communicate on all of them. A
starved loader moves data on all of them. A hang moves nothing, because
nothing runs.

### Who waits for whom

A data-parallel step ends with a collective. Every rank hands its gradients
to the all-reduce, and no rank leaves the step until all of them arrive. So
a slow rank costs more than its own time. The ranks that finish early spend
the difference in the communicate phase. In the slow-node row, ranks 0 and 2
spent about 0.77 of each step waiting, and all three ranks ran at the same
3.6 steps per second.

Find the rank with the lowest communicate share. It is usually the rank the
others wait for. If its compute is the outlier, the fault is on that rank (a
slow node). If its data phase is, its loader is slow. If every rank computes
at the same speed and communicate is high on all of them, the time goes into
the transfer between ranks, or into a rank that has stopped. The same holds
for a watchdog timeout: the [Flight Recorder write-up][fr] says the rank that
first raises one is rarely the one that caused it.

### A slow node

Kubernetes can change a running container's CPU limit in place, through the
Pod's `resize` subresource, and the restart count does not move. In-place
resize was alpha in v1.27, beta in v1.33 and went GA in v1.35
([Kubernetes blog][resize-blog]). The [resize task page][resize-task] asks
for a server at 1.33 or later and kubectl at least v1.32. Step 10 takes rank 1
from a CPU limit of 1 to 250m, and the lab's own output shows the limit at
250m and the restart count at 0. The kubelet writes the new limit into the
container's cgroup: with the usual 100 ms period a limit of 250m is a
`cpu.max` quota of 25000 (`25000 100000`), 25 ms of CPU in every 100 ms. That
is arithmetic from the limit, not a value the run printed. How a CPU limit
becomes a quota is in [19.02][c1902].

Rank 1 computes 0.226 s per step against about 0.06 s on the others. The
steps per second do not name the slow rank, because all three move at rank 1's
pace. The per-rank split does.

### A slow network

The lab adds a 25 ms delay on rank 2's link. A Pod's `eth0` is one end of a
veth pair. The other end sits in the network namespace of the kind node, which
is a container of its own, so the lab runs `tc` on the node with
`docker exec`. It reads the peer's index from inside rank 2
(`/sys/class/net/eth0/iflink`), matches it in `ip -o link` on the node to get
the host-side name, and adds a `netem` qdisc to that device
([`tc-netem`][netem]). The kind node image installs iproute2, so `tc` is
already there ([kind's base Dockerfile][kind-dockerfile]), and no Pod gets
`NET_ADMIN`.

A qdisc on the host-side device shapes the packets that leave the node
towards that Pod. Every rank's all-reduce includes a transfer with rank 2, and
the collective is synchronous, so all three ranks wait (a reading of how the
two fit together, which the numbers support): compute is equal on every rank
(0.066 to 0.068) and about 0.72 of every rank's step is communicate. No rank is
behind on compute, so there is no straggler to name. Treat the 25 ms as a
picture of the signature, not a measurement of a GPU network: it applies to
the TCP traffic that gloo uses, and a fabric that bypasses the kernel network
stack, as RDMA does, would not pass through that qdisc. A Pod cannot reach the
host-side end of its own veth, which is why `tc` runs in the node container.
The module is `sch_netem`: the runner's kernel loaded it on demand, and a
Docker host whose kernel lacks it cannot run step 11.

### A starved loader

This fault leaves compute alone and slows the input. The lab writes a control
file on the checkpoint volume, and each rank adds 0.2 s to its data phase for
every step. The data share rises from about 0.045 to about two thirds on every
rank, compute stays near 0.08 s per step, and the stand-in MFU falls from
0.521 to 0.178. A starved loader is the one fault where the data phase itself
takes over. A loader that is slow on one rank only looks like a slow network
from the other ranks, with one difference: that rank's data phase is the
outlier, and `TrainInputStraggler` fires on it.

`GPUAllocatedIdle` also fires in the alert list of step 12. It comes from the
idle GPU that the lab set up in step 9, not from the loader. A second alert in
the list is often a separate problem, so read an alert list as one alert per
cause. The fix for a starved loader is the data path, in [12.25](25-placing-and-feeding-large-training-jobs.md#the-starved-loader).

### A hang

A hang is the case where the step counter stops. The lab sends SIGSTOP to
rank 1's worker through `kubectl exec`. A process that is PID 1 in its
container ignores signals that it receives from inside its own PID namespace,
because the kernel protects init, and in the lab's first attempt `kill -STOP`
on a Python PID 1 left the process sleeping. So the lab keeps a shell as PID 1
and runs the Python worker as the shell's child. The worker writes its own PID
to `/tmp/worker.pid`, and step 15 stops that PID and prints
`State:  T (stopped)`.

What the metrics show, each alert timed by its own poller:

- `TrainRankScrapeFailing` fires first, 44 s after the stop. The kernel stops
  every thread of the process, the metrics thread included, so the scrape of
  rank 1 fails and `up` goes to 0. It needs only a failed scrape and its 30 s
  hold.
- `TrainNoProgress` fires at 61 s. The 30 s rate window has to empty of steps
  first, and then the alert holds 30 s. The step rate of ranks 0 and 2 is 0,
  goodput is 0, and rank 1 has no rate line at all.
- `TrainCheckpointStale` fires at 91 s. It cannot fire sooner than the 60 s
  threshold plus its 30 s hold. The newest checkpoint was 94 s old.
- `TrainRankMissing` is listed too: rank 1's series went stale, so only two
  ranks report.

Then the gloo timeout, set to 150 s in the lab, ends the job. Rank 0 was
waiting to receive and rank 2 was waiting to send. Both logged a
`Timed out waiting 150000ms` error at the same step (2846), the first for a
`recv` and the second for a `send`, and both exited with code 1. Rank 1 still
reads `Running`, because it is stopped and never reaches its own timeout, so
`kubectl get pods` shows two `Failed` Pods and one healthy-looking one.

Then no rank is left to report: the two failed Pods stop serving, so their
series go stale, and rank 1 does not answer. `TrainRankMissing` and
`TrainNoProgress` read series that no longer exist, so they go quiet. Only
`TrainRankScrapeFailing` (for rank 1) and `TrainJobGone`, at 195 s after the
stop, are left. Without the second alert, a job that dies completely would be
quieter than one that hangs. Without the lab's 150 s, the other ranks could
have waited for the gloo default of 30 minutes ([distributed docs][pt-dist]),
and these alerts are the only thing that would have said so.

## The GPU forms of the same faults

The lab runs gloo on CPU, so it has no GPU watchdog and no GPU trace. On a
GPU job the collectives run through NCCL. Everything in this section is cited
from upstream pages and was not run: it needs NCCL and GPUs. The Job deadline
that bounds a hang from outside, and the recovery after it, are in
[12.21][c1221-drill5].

**The NCCL watchdog.** The timeout that ends a hung NCCL job is raised by
PyTorch's watchdog thread, not by the NCCL library. The default is 10 minutes
for NCCL and 30 minutes for the other backends ([distributed docs][pt-dist]),
so a hung collective can hold devices for that long. Meta's
[Flight Recorder write-up][fr] found that almost all watchdog timeouts are
collective desync, not slowness or a hung kernel: the ranks call collectives
in a different order, or do not call one at all, so they wait on each other. A
longer timeout does not fix a desync. The write-up names CPU-side stalls, such
as data loading, checkpointing and compilation on one rank, as a common cause:
the stalled rank never schedules the collective, and the other ranks time out.
Find the rank that is not in the collective, and do not start with the ranks
that timed out.

**TORCH_NCCL_ASYNC_ERROR_HANDLING.** This variable sets what PyTorch does
after the watchdog finds an async NCCL error. The documented values are 0 (no
handling), 1 (abort the communicator and tear down the process), 2 (only abort
the communicator) and 3 (tear down the process without aborting the
communicator). The default is 3 ([environment variables][pt-env]). Write the
value into the job's manifest so a reader does not have to guess.

**Flight Recorder.** It is a per-rank ring buffer on the CPU side, shared by
all process groups. For each collective it keeps the type, the state (not
scheduled, scheduled, started or completed), the input and output dtype and
size, and the call stack. A dump is triggered at a timeout, and a side
channel on a `TCPStore` tells the other ranks to dump too ([PyTorch
blog][fr]). `TORCH_NCCL_TRACE_BUFFER_SIZE` sets how many events the buffer
keeps, and 0 turns the recorder off. `TORCH_NCCL_DUMP_ON_TIMEOUT` asks for the
dump and needs a buffer size above 0 ([environment variables][pt-env]).

The two PyTorch pages disagree on the variable that names the dump file. The
2.15 environment-variable page names `TORCH_NCCL_DEBUG_INFO_TEMP_FILE`. The
Flight Recorder tutorial names `TORCH_FR_DUMP_TEMP_FILE`, with the default
prefix `/tmp/nccl_trace_rank_`, one file per rank, a default buffer of 2000
entries and the analyser `torchfrtrace DIR` ([tutorial][fr-tutorial]). Check
which name your PyTorch version reads, and point the dump at a volume, because
a container's `/tmp` does not survive a restart. The blog lists Gloo among the
backends planned for Flight Recorder, so gloo has no recorder today. The lab's
per-phase timer is the stand-in: it shows where the time of finished steps
went, but it has no call stack and says nothing about a step that never ends.

**Timing a phase on a GPU.** The lab's split of each step into data, compute
and communicate is a stand-in that holds for a synchronous, serial CPU gloo
loop. On a GPU it does not carry over unchanged. CUDA launches are
asynchronous: PyTorch says that by default GPU operations are asynchronous, and
that time measurements without synchronisation are not accurate ([CUDA
semantics][pt-cuda]). A host-side timer around the forward and backward pass
then measures the launch of the kernels, not their run, until something
synchronises. Time the phases with CUDA events, with `torch.cuda.synchronize()`
before each reading, or take them from the profiler. DDP also overlaps
communication with compute: its reducer starts an asynchronous all-reduce on a
bucket as soon as that bucket's gradients are ready, while backward goes on
([DDP design notes][pt-ddp]). The communicate phase of a real step is therefore
only the exposed part, the all-reduce time that backward did not hide. A job
can have a small communicate share and still be network-bound, and the
compute-versus-communicate rule of this chapter should be read with that in
mind.

**Straggler detection as a product.** CoreWeave ships GPU straggler detection
as part of Mission Control, and its SUNK pages describe a plugin that tracks
each GPU of a distributed job and flags the rank that falls out of sync
([CoreWeave docs][cw-enable], [straggler detection][cw-straggler]). Its job
monitoring tutorial says the NCCL panels sample at one-minute intervals and
that jobs under about two minutes leave them empty or sparse ([tutorial][cw-monitor]).
The pages give no detection threshold, and a product's settings can change, so
the chapter states none. The habit is the same either way: name the rank first,
then the phase, then the resource.

## GPU efficiency: busy is not useful

A GPU can read busy and still spend its time on work that does not move
training forward. The reverse happens too: a GPU that reads low may be the
one waiting on everything else.

### What DCGM_FI_DEV_GPU_UTIL_RATIO says

NVML defines the utilisation it reports as a share of time, not a share of
work. The field `nvmlUtilization_t.gpu` is documented as "Percent of time
over the past sample period during which one or more kernels was executing
on the GPU." ([NVML utilization structure][nvml]). This chapter takes DCGM's
GPU utilisation field to be that NVML figure. That equivalence is assumed
here, not sourced.

Two things follow. The number counts time, not work. And, as an inference from
the definition and not a claim the NVML page makes, a kernel that occupies one
SM for the whole sample period would read 100 percent, the same as a kernel
that keeps every SM full, and a kernel that spins while it waits for a peer in
a collective is still a kernel that is running. A GPU can therefore read near
100 percent while most of it does little useful work. The lab does not
measure this.

DCGM exported this field as `DCGM_FI_DEV_GPU_UTIL`, in percent. dcgm-exporter
4.9.0 renamed it to `DCGM_FI_DEV_GPU_UTIL_RATIO`, a value from 0 to 1
(chapters [12.02][c1202] and [12.12][c1212] both record the rename). A panel
or rule written for the percent scale reads values a hundred times too small
once the name changes. Every reading in this chapter comes from the `_RATIO`
name, and the stub exporter returns whatever value it was given. The stub's
0.92 in step 13 is not a measurement, so use the lab to see the alert and its
wiring, not to judge utilisation.

### The profiling fields

Utilisation says that some kernel ran. The profiling fields say how much of
the hardware that kernel used, and DCGM reads them from the GPU's hardware
counters. The [DCGM field ID reference][dcgm-fields] lists these current
names and IDs, and only the `_RATIO` names. The older name of each, without
the `_RATIO` suffix, is the one in the 4.8.4 [default counters
file][ctr484] of dcgm-exporter:

| Field (ID) | What it measures | Older name |
|---|---|---|
| `DCGM_FI_PROF_GR_ENGINE_UTIL_RATIO` (1001) | the ratio of time the graphics engine is active | `DCGM_FI_PROF_GR_ENGINE_ACTIVE` |
| `DCGM_FI_PROF_SM_UTIL_RATIO` (1002) | the ratio of cycles an SM has at least one warp assigned | `DCGM_FI_PROF_SM_ACTIVE` |
| `DCGM_FI_PROF_SM_OCCUPANCY_RATIO` (1003) | the ratio of warps resident on an SM | `DCGM_FI_PROF_SM_OCCUPANCY` |
| `DCGM_FI_PROF_TENSOR_UTIL_RATIO` (1004) | the ratio of cycles a tensor pipe is active | `DCGM_FI_PROF_PIPE_TENSOR_ACTIVE` |
| `DCGM_FI_PROF_DRAM_UTIL_RATIO` (1005) | the ratio of cycles the device memory interface is active | `DCGM_FI_PROF_DRAM_ACTIVE` |

dcgm-exporter's [default counters file][dcgm-default] enables the
utilisation, graphics-engine, tensor and DRAM fields, and comments out the SM
utilisation and SM occupancy fields, so a stock install does not return those
two series. To collect them, enable those lines in the counters file you
mount. DCGM provides the metrics at 1 Hz by default, and the collection "will
conflict with usage of other developer tools from NVIDIA", such as Nsight
Systems and Nsight Compute ([feature overview][dcgm-overview]), so a profiling
session on a GPU that the exporter is profiling needs the exporter's profiling
paused first. None of this was run: the stub has no profiling series.

### MFU in practice

[12.22][c1222-mfu] defines MFU and the wall-clock terms once. The lab runs CPU
ranks (torch 2.15.0+cpu), so there is no GPU peak to divide by. Each rank
measures its own peak with a matrix multiply when it starts, and the recording
rule `job:train_mfu:ratio` divides by that. The result is a stand-in that shows
the pattern, not a real hardware efficiency. The useful reading is the change:
0.521 on the healthy job, 0.194 under the slow node and 0.178 under the
starved loader. The two faults cut it by about the same amount and look
different in the phase split, which is why MFU alone does not name a cause.

A real MFU needs the datasheet peak of the device (12.22 uses 989.5 TFLOPs
for a dense BF16 H100), which the lab does not have.

### A starved loader looks like an idle GPU

When the loader falls behind, the GPU waits for the next batch. No kernel runs
during that wait, so the utilisation field drops as well (an inference from
the definition above), and a rule on utilisation alone cannot tell a starved
loader from an idle GPU. Three signals separate them. The data phase takes a
growing share of each step. The compute time per step does not change. MFU
falls. Step 12 shows all three. The fix is the data path, in [12.25](25-placing-and-feeding-large-training-jobs.md#the-starved-loader).
If the data share is small and compute per step is unchanged, look at the
checkpoint writes and, on a compiled model, at compilation: the [Flight
Recorder write-up][fr] names both as CPU-side stalls.

## Allocated but idle

A GPU that a Pod holds and does not use costs as much as a busy one.
[12.02][c1202] says to alert on allocated-but-idle GPUs and writes no rule.
This is that rule.

### The rule

The rule is `GPUAllocatedIdle`, from `gpu-efficiency.rules.yml`. Its
expression:

```promql
(avg_over_time(DCGM_FI_DEV_GPU_UTIL_RATIO[2m]) < 0.05)
and on (namespace, pod)
(sum by (namespace, pod)
  (kube_pod_container_resource_requests{resource="nvidia_com_gpu"}) > 0)
```

The left side is each GPU's utilisation, averaged over two minutes, below
0.05. The right side is the set of Pods that request a GPU. The series comes
from kube-state-metrics: `kube_pod_container_resource_requests` is marked
STABLE in its docs, and the page suggests `kube_pod_resource_request` from
kube-scheduler as the more precise source ([pod metrics][ksm-pod]). The
resource name is `nvidia_com_gpu`.

The `and on (namespace, pod)` clause keeps only the idle GPUs whose holding
Pod asks for one. A GPU that no Pod asks for does not match, so the rule
stays quiet about it. That is the point of the join. The join sees only
device-plugin requests: a Pod that gets its GPU through a DRA claim
([12.11][c1211]) or a MIG resource name such as `nvidia.com/mig-1g.5gb` has no
matching series, and this rule never fires for it without its own selector. The lab holds the rule
for 1 minute. A production rule would hold it for 30 minutes to hours, so a
job between two phases does not page anyone.

The stub's series carry a `gpu` label and no Pod labels, so the stub job's
`metric_relabel_configs` maps gpu 0 to the Pod `gpu-busy` and gpu 1 to
`idle-notebook` ([12.08][c1208] does the same). A real dcgm-exporter adds
`namespace`, `pod` and `container` labels itself, with its Kubernetes mapping,
which was not run here.

The node advertises two GPUs it does not have, by a status patch as
[12.12][c1212] does, so two Pods can request one each. Step 9 starts both
Pods and edits the stub's ConfigMap so that the GPU of `idle-notebook` reports
0.01. The kubelet refreshes a mounted ConfigMap within about a minute, and the
rule averages over two minutes and then waits its 1 minute, so the alert lags
the change by several minutes. A poller that starts at the edit times it: the
alert fired 248 s after the edit, which fits that sum, though the lab does not
measure the split. It was already firing during step 12.

### What the rule drives

The alert does not reclaim anything. It starts a decision. Three things can
act on it: the culler in [12.05][c1205] for a notebook, a Kueue quota or
preemption in [12.16][c1216], or a ticket for a person to read. The rule's
`runbook` annotation says the same in one line. The alert fires for
`idle-notebook` on gpu 1 and for no other Pod, and it names
`p12-24-train/idle-notebook`, not a GPU index alone. The busy GPU, at 0.92, is
far above the threshold.

### An idle GPU nobody holds

The reclaim step is done by hand in the lab: delete the Pod that holds the
idle GPU. The alert cleared 13 s after the delete, while the stub kept
reporting 0.01 on gpu 1. The relabel rule is a fixed mapping from the GPU
index to a Pod name, so the series still says `idle-notebook` after the Pod
is gone (an inference from the wiring). The GPU is still idle, and it is now
unheld. That is capacity, not a waste to chase: a new Pod that asks for a GPU
can take it, and the rule should not page anyone for it. The join is what
ended the alert. Without it, the alert would keep firing for a GPU that no one
holds and would name nobody to act on. [12.12][c1212]'s rules cover a GPU that
went missing, and this rule does not.

## When the error is a memory error

A GPU job that fails with "out of memory" can fail for three different
reasons, and the fix for one can make another worse. [12.17][c1217-oom]
separates them, runs the first and cites the other two, so this chapter does
not repeat it. `OOMKilled` is [the host memory limit][c1217-host], a CUDA
error in the logs is [the process, mid-run][c1217-cuda], and an engine that
cannot allocate at start is [the KV cache][c1217-kv]. Lowering
`--gpu-memory-utilization` is not a blanket fix, and 12.17 shows the case
where it backfires. To tell `OOMKilled` apart from `Evicted`, read
[19.01][c1901].

## Hands-on: three ranks, four faults and an idle GPU

**Run it with its script.** The blocks below show what
[labs/12-24.sh](../examples/security-lab/labs/12-24.sh) runs, so do not paste
them as they stand.

Steps 1 to 3 need no cluster. Steps 4 to 9 build a cluster, start a healthy
job, show a denied request and start two Pods that ask for a GPU. Steps 10 to
12 and 15 inject a slow node, a slow network, a starved loader and a hang,
step 13 reads the idle GPU that step 9 set up, and step 14 measures the
footprint. Each fault is read from the metrics. Every fault is injected on purpose,
and the script removes the first three again. Steps 3, 8 (the denied request)
and 15 are marked deliberate because they end in a failure: a failed test, a
refused connection and a job that exits.

Run the lab from the repository root with
`bash full-guide/examples/security-lab/labs/12-24.sh`. It takes about 13
minutes on a 4 vCPU runner. Run it only against a machine you own: it creates
and deletes a kind cluster and runs `docker exec` on the node. The variables (`$NS`, `$OBS`, `$NODE`, `$V`, `$IMG`, `$STUB`), the files
(`netpol.yaml`, `ranks.yaml`, `scrape.txt`) and the helpers (`pq` for one
PromQL query, `byrank` for a per-rank result, `firing` for the alerts firing
now) are defined in the script, which also holds every manifest in full, with
the baseline on every Pod. Where a step needs a manifest to be understood, the
chapter shows a fragment with no `kind:` line. The output is the recorded run.

### Lab header

- **Tier:** A (kind). No GPU. The DCGM exporter is the stub from
  [12.12](12-gpu-fleet-operations.md).
- **Versions:** kind v0.33.0; the node image `kindest/node:v1.37.0`, pinned
  by digest; kubectl v1.37.2; promtool 3.16.0; torch 2.15.0+cpu; numpy
  2.5.5; Prometheus v3.16.0 and kube-state-metrics v2.21.0, both pinned by
  digest; `python:3.12-slim` at the digest that 12.12 pins
  (`sha256:5b5fe805...`). The registry's index digest for that tag moved on
  to `sha256:d3483490...` by 2026-12-22. The old pin still resolves, and the
  lab keeps it so the image stays the one 12.12 built.
- **Checks:** each download is checked against its SHA-256. The promtool
  pin comes from the release's published `sha256sums.txt`, and the script
  stops on a mismatch. kind and kubectl are checked the same way.
- **Recorded run:** a GitHub-hosted runner with Ubuntu 26.04, kernel
  7.0.0-1024-azure, 4 vCPU and 16 GiB. The [run is here][run]. It was the
  fourth run of the script on a runner. The first three ran before the review
  round's changes, and run 4 is the recording this chapter's numbers come
  from.
- **Harness header:** the transcript's first lines read "a kind cluster of 0
  nodes". They do not describe the cluster: the script makes its own (the
  harness runs it as `cluster=none`), with one node at v1.37.0.
- **Time:** the job took 13 minutes. The cluster was ready in 43 seconds,
  and the image was built and loaded in 65 seconds.
- **Memory (step 14, every pod running):** 1.7 GiB steady by
  `docker stats`, 985 MiB for the pods, and a node peak of 4.1 GiB (4180 MiB). Of the
  node's memory, 2422 MiB was file cache when step 14 read it.
- **Host needs:** step 11 needs the `sch_netem` module in the kernel of the
  Docker host, and a desktop VM kernel may lack it. Step 14 reads
  `/proc/pressure`, which is Linux only, and prints a note without it.
- **Guards:** the script refuses a remote Docker engine and any kube context
  that does not start with `kind-`. etcd runs with fsync off
  (`unsafe-no-fsync`). That setting is for this lab only. On a node that
  holds data it makes etcd unsafe.
- **If something fails:** see
  [What did not work the first time](#what-did-not-work-the-first-time).

### Part A: the rules, proven without a cluster

#### Step 1: the tools

Each tool is downloaded at a pinned release, and the script checks its SHA-256
and prints one line per tool. It then prints the versions it installed: kind
v0.33.0, kubectl v1.37.2 and promtool 3.16.0.

<!-- gate: output -->
```
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
promtool 3.16.0: sha256 68727009472a2c02... matches the pin and the published file
```

#### Step 2: promtool checks and tests

`promtool check rules` checks the syntax and names of the rule files.
`promtool test rules` runs the unit tests: each writes input series, evaluates
the rules at a set time and compares the alerts it gets with the alerts it
expects ([unit testing page][promtool-unit]). The lab also counts the cases.

```bash
promtool check rules training-alerts.rules.yml gpu-efficiency.rules.yml
promtool test rules training-alerts.test.yaml gpu-efficiency.test.yaml
grep -c '^  - name:' training-alerts.test.yaml gpu-efficiency.test.yaml
```

<!-- gate: output -->
```
Checking training-alerts.rules.yml
  SUCCESS: 16 rules found
# ...
Processing test file: gpu-efficiency.test.yaml
  SUCCESS

training-alerts.test.yaml:10
gpu-efficiency.test.yaml:1

check: the unit tests pass: ok
```

#### Step 3 (deliberate): a wrong test

This step fails on purpose. The script copies the test file with every
`eval_time: 2m` changed to `eval_time: 70s`, so the cases expect their alerts
10 s after the fault began, before the rules have held for their 30 s, and
promtool must report a failure. A test that cannot fail proves nothing. Run
the command with bash, because `PIPESTATUS` is a bash variable.

```bash
sed 's/eval_time: 2m$/eval_time: 70s/' training-alerts.test.yaml > wrong.test.yaml
promtool test rules wrong.test.yaml 2>&1 | grep -v '^$' | head -n 14; echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```
Processing test file: wrong.test.yaml
  FAILED:
    name: one rank that computes five times as long fires TrainStraggler for that rank only,
    alertname: TrainStraggler, time: 1m10s, 
        exp:[
            0:
              Labels:{alertname="TrainStraggler", job="train", rank="1", severity="warning"}
              Annotations:{summary="Rank 1 computes 5 times as long per step as the median rank."}
            ], 
        got:[]
# ...
exit=1
```

The exit code is 1. promtool lists the alert it expected at `time: 1m10s`,
and `got` is empty, because the alert is still pending.

### Part B: a cluster of its own

Part B shows fragments of the manifests in `labs/12-24.sh`, with no `kind:`
line, and the output of the run.

#### Step 4: kind create

The script creates one kind cluster named `p12-24-obs`, with one node, Pod
Security at `restricted` by default (the guide's usual admission
configuration) and etcd set to skip fsync (the lab setting from the header).
It prints the context and the time the cluster took:

<!-- gate: output -->
```
kubectl context: kind-p12-24-obs
the cluster was ready after 43 seconds
```

The node is a Docker container, and step 11 runs `tc` there, so the script
confirms that the node image has it:

```bash
docker exec "$NODE" sh -c 'command -v tc; tc -V'
```

<!-- gate: output -->
```
/usr/sbin/tc
tc utility, iproute2-6.15.0, libbpf 1.5.0
```

`kubectl get nodes` shows one node, `Ready`, at v1.37.0.

#### Step 5: namespaces, default-deny and a ServiceAccount

There are two namespaces. `p12-24-train` holds the ranks, and `p12-24-obs`
holds Prometheus, kube-state-metrics and the stub exporter. Both carry the
`restricted` Pod Security label (`pod-security.kubernetes.io/enforce:
restricted`) and a default-deny NetworkPolicy. It has an empty pod selector
and both policy types but no rules (`spec: {podSelector: {}, policyTypes:
[Ingress, Egress]}`), so it allows no ingress and no egress until another
policy names the traffic.

The ranks and the two GPU Pods run as a ServiceAccount named `train`, with
`automountServiceAccountToken: false`, so nothing runs as the namespace's
`default` account. The allows that the scrapes need come next. The training
namespace gets `allow-training-group`. The monitoring namespace gets
`prometheus` and `kube-state-metrics`. Step 7 adds one more for the stub
exporter. The [NetworkPolicy][netpol] reference explains how the rules
combine. The Prometheus policy has no ingress rule at all: nothing in the
cluster may open a connection to it, and the lab reads it through
`kubectl port-forward`, which runs inside the Pod's own network namespace.
This is the part of `allow-training-group` that answers the first threat of
the chapter, a metrics port that any Pod can read:

```yaml
metadata: {name: allow-training-group, namespace: p12-24-train}
spec:
  podSelector: {matchLabels: {ml.bookstore/training-group: p12-24}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {ml.bookstore/training-group: p12-24}}}]
    - from:                    # Prometheus reads the metrics port
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-24-obs}}
          podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}
      ports: [{protocol: TCP, port: 9100}]
```

The ranks also have an egress rule to their own group and to cluster DNS,
and nothing else. The step applies the policies and lists the namespaces with
their Pod Security label. `outsider-egress` belongs to step 8:

```bash
kubectl apply -f netpol.yaml | sed 's/ created//'
kubectl get ns "$NS" "$OBS" -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```
# ...
serviceaccount/train
networkpolicy.networking.k8s.io/outsider-egress
# ...
networkpolicy.networking.k8s.io/prometheus
networkpolicy.networking.k8s.io/kube-state-metrics
NAME           STATUS   AGE   ENFORCE
p12-24-train   Active   0s    restricted
p12-24-obs     Active   0s    restricted
```

Both namespaces are `Active` with `ENFORCE` set to `restricted`.

#### Step 6: the image

The training image is built in the lab, not pulled. It starts from
`python:3.12-slim` at the digest that
[12.12](12-gpu-fleet-operations.md) pins. The wheels are hash-pinned. The
torch wheel is the CPU build, 2.15.0+cpu, and numpy 2.5.5 comes from the
file that [12.21](21-training-that-survives-failure.md) uses. `kind load` puts
the image on the node, so the cluster needs no registry.

```bash
docker build --progress=plain -t "$IMG" img 2>&1 | grep -E 'torch 2\.|ERROR' | sed 's/^#[0-9]* [0-9.]* //'
docker image inspect "$IMG" --format '{{.Size}} bytes'
kind load docker-image "$IMG" --name "$CLUSTER" >/dev/null 2>&1; echo "kind load exit=$?"
```

<!-- gate: output -->
```
torch 2.15.0+cpu numpy 2.5.5 gloo True
323392998 bytes
kind load exit=0
```

`gloo True` reports that the gloo backend is available to torch. The image is
323 MB, and the build and load took 65 seconds.

#### Step 7: Prometheus, kube-state-metrics, the stub

Prometheus runs without an operator. It is a plain Deployment that reads its
configuration and its two rule files from ConfigMaps. kube-state-metrics
v2.21.0 exports the state of Kubernetes objects, including the GPU requests
that step 9 uses. The script starts it with
`--resources=namespaces,nodes,pods` and gives its ClusterRole list and watch
on those three resources only. The stub DCGM exporter is the one from 12.12,
unchanged. It is a DaemonSet that reads its values from a mounted ConfigMap,
so the lab needs no GPU.

```bash
kubectl -n "$OBS" create configmap prometheus-config --from-file=prometheus.yml
kubectl -n "$OBS" create configmap prometheus-rules --from-file=training-alerts.rules.yml --from-file=gpu-efficiency.rules.yml
kubectl apply -f monitoring.yaml | sed 's/ created//' | wc -l
kubectl -n "$OBS" apply -f "$STUB" | sed 's/ created//'
kubectl -n "$OBS" rollout status deployment/prometheus-server deployment/kube-state-metrics daemonset/dcgm-exporter-stub --timeout=300s
```

<!-- gate: output -->
```
configmap/prometheus-config created
configmap/prometheus-rules created
8
# ...
networkpolicy.networking.k8s.io/dcgm-exporter-stub
# ...
deployment "prometheus-server" successfully rolled out
# ...
deployment "kube-state-metrics" successfully rolled out
# ...
daemon set "dcgm-exporter-stub" successfully rolled out
```

The `8` is one line for each object applied from the monitoring manifest.

#### Step 8: three ranks, one Prometheus

Each rank is a Pod in `p12-24-train` with the `app=train` label, under the
baseline from [01.01](../01-core-workloads/01-pods.md#baseline). It serves its
metrics on port 9100, and Prometheus scrapes that port. The lab starts the
three ranks, waits for them, then waits 75 s so that every 30-second window
holds healthy data and the step-time reference exists:

```bash
kubectl apply -f ranks.yaml | sed 's/ created//'
kubectl -n "$NS" wait --for=condition=Ready pod -l app=train --timeout=240s
```

The next commands check the exposition text, which the lab keeps in
`scrape.txt`. They count the `train_` series, show the ones the rules use, run
`promtool check metrics` on the text and list the rule groups Prometheus
loaded:

```bash
grep -c '^train_' scrape.txt
grep -E '^train_(steps_total|samples_total|phase_seconds_total|world_size|checkpoint_interval_seconds|step_seconds_(count|bucket\{rank="1",le="(0.1|0.15|\+Inf)"\}))' scrape.txt
promtool check metrics < scrape.txt 2>&1; echo "promtool check metrics: exit=$?"
pq 'count(up{job="train"} == 1)' '"ranks scraped: " + .data.result[0].value[1]'
curl -sS http://127.0.0.1:19091/api/v1/rules | jq -r '.data.groups[] | "rule group \(.name): \(.rules | length) rules"'
```

<!-- gate: output -->
```
27
# ...
train_steps_total{rank="1"} 1196
# ...
train_phase_seconds_total{rank="1",phase="data"} 5.480792
train_phase_seconds_total{rank="1",phase="compute"} 92.673719
train_phase_seconds_total{rank="1",phase="communicate"} 23.238985
train_world_size{rank="1"} 3
train_checkpoint_interval_seconds{rank="1"} 20.0
promtool check metrics: exit=0
ranks scraped: 3
rule group gpu-efficiency: 1 rules
rule group train-alerts: 10 rules
rule group train-signals: 6 rules
```

Rank 1's scrape has 27 `train_` lines and passes `promtool check metrics`. The
rule groups hold 1, 10 and 6 rules. Prometheus sees one `up` series per rank,
each with a `pod` label. The last check is the baseline of a healthy job, each
query against the same 30-second window:

```bash
echo "steps per second:"; byrank 'sum by (rank) (rate(train_steps_total[30s]))'
echo "median step time, seconds:"; pq 'histogram_quantile(0.5, sum by (le) (rate(train_step_seconds_bucket[30s])))' '.data.result[0].value[1] | tonumber * 1000 | round / 1000'
echo "share of the step in each phase:"; byrank 'job_rank_phase:train_phase_share:ratio'
echo "compute seconds per step:"; byrank 'job_rank:train_compute_seconds_per_step:ratio'
echo "training goodput (against the healthy step time) and the stand-in MFU:"; pq 'job:train_goodput:ratio' '.data.result[0].value[1] | tonumber * 1000 | round / 1000'; pq 'job:train_mfu:ratio' '.data.result[0].value[1] | tonumber * 1000 | round / 1000'
echo "age of the newest checkpoint, seconds:"; pq 'time() - max(train_checkpoint_last_success_timestamp_seconds)' '.data.result[0].value[1] | tonumber | round'
echo "alerts firing: $(firing)"
```

<!-- gate: output -->
```
steps per second:
rank 0: 9.64
rank 1: 9.68
rank 2: 9.64
median step time, seconds:
0.114
share of the step in each phase:
rank 0 data: 0.045
rank 0 compute: 0.771
rank 0 communicate: 0.183
rank 1 data: 0.045
rank 1 compute: 0.768
rank 1 communicate: 0.187
rank 2 data: 0.044
rank 2 compute: 0.738
rank 2 communicate: 0.218
compute seconds per step:
rank 0: 0.079
rank 1: 0.079
rank 2: 0.076
training goodput (against the healthy step time) and the stand-in MFU:
0.98
0.521
age of the newest checkpoint, seconds:
21
alerts firing: none

check: the three ranks are scraped: ok
```

The ranks run at about 9.6 steps per second with a median step time of
0.114 s, and compute takes about three quarters of each step. No alert fires.
These are the baselines the other rules are measured against: the ranks are
within 4 percent of each other on compute per step, and the communicate and
data shares are far from the 0.5 and 0.4 thresholds.

#### Step 8, continued (deliberate): a Pod that is not Prometheus

The first threat of the chapter says any Pod can read the metrics port. This
step tries it. A Pod named `outsider` in the training namespace has no
training-group label and runs the same baseline as the ServiceAccount
`train`. A policy of its own, `outsider-egress`, lets it resolve DNS and open
connections to the ranks' port and to the API server, so only the ranks'
ingress policy can stop it. The Pod tries both and prints the result:

```bash
kubectl apply -f outsider.yaml | sed 's/ created//'
kubectl -n "$NS" logs outsider
```

<!-- gate: output -->
```
pod/outsider
# ...
API server: connected
rank-0 metrics port: TimeoutError
```

The Pod reaches the API server, so its own network works, and its connection
to `rank-0:9100` gets no answer: the packets are dropped, and after 5 s the
Pod prints `TimeoutError`. Prometheus, which `allow-training-group` names,
reads the same port every 5 s. The lab checks both lines.

#### Step 9: two Pods ask for a GPU

In step 7 the script patched the node's status to advertise two GPUs that it
does not have, as [12.12](12-gpu-fleet-operations.md) does in its step 7. Two
Pods, `gpu-busy` and `idle-notebook`, each ask for one. They carry the
baseline and the `train` ServiceAccount, and set `nvidia.com/gpu: 1` under
`resources.limits`. The lab lists both Pods by their GPU limit, then queries
kube-state-metrics for the GPU requests:

```bash
kubectl -n "$NS" get pods -l app=gpu-holder -o custom-columns=NAME:.metadata.name,GPU:.spec.containers[0].resources.limits.nvidia\\.com/gpu
pq 'kube_pod_container_resource_requests{resource="nvidia_com_gpu"}' '.data.result[] | "\(.metric.namespace)/\(.metric.pod) requests \(.value[1]) \(.metric.resource)"' | sort
```

<!-- gate: output -->
```
NAME            GPU
gpu-busy        1
idle-notebook   1
p12-24-train/gpu-busy requests 1 nvidia_com_gpu
p12-24-train/idle-notebook requests 1 nvidia_com_gpu
```

The Pods set only a limit, and Kubernetes takes the request of an extended
resource from its limit. The script then edits the stub's ConfigMap so that
the GPU of `idle-notebook` reports 0.01 instead of the 0.35 that 12.12's stub
ships with, and starts a background poller that times `GPUAllocatedIdle` from
that edit. The alert is read in step 13, long after steps 10 to 12 have run.

#### Step 10: a slow node

Rank 1 loses three quarters of its CPU while the job runs. The patch resizes
the running container in place, so the Pod is not replaced and the other
ranks wait for it ([resize task][resize-task]). The script waits for the
alert and prints how long it took, counted from the fault. Then it reads the
per-rank values with the queries of step 8:

```bash
kubectl -n "$NS" patch pod rank-1 --subresource resize --patch '{"spec":{"containers":[{"name":"trainer","resources":{"requests":{"cpu":"125m"},"limits":{"cpu":"250m"}}}]}}' | sed 's/ patched//'
kubectl -n "$NS" get pod rank-1 -o jsonpath='cpu limit {.spec.containers[0].resources.limits.cpu}, restarts {.status.containerStatuses[0].restartCount}{"\n"}'
```

<!-- gate: output -->

```text
pod/rank-1
cpu limit 250m, restarts 0

TrainStraggler fired 50 s after the fault
# ...
compute seconds per step:
rank 0: 0.06
rank 1: 0.226
rank 2: 0.061
share of the step in each phase:
rank 0 data: 0.014
rank 0 compute: 0.218
rank 0 communicate: 0.768
rank 1 data: 0.052
rank 1 compute: 0.817
rank 1 communicate: 0.131
# ...
training goodput, MFU:
0.367
0.194
alerts firing: TrainGoodputLow, TrainStraggler(rank 1)

check: TrainStraggler names rank 1 only: ok
the CPU limit is back; alerts firing: none
```

`TrainStraggler` fired 50 s after the fault and named rank 1 alone, and the
restart count stayed at 0. Goodput fell to 0.367, so `TrainGoodputLow` fired
too. The script restores the limit afterwards, and the alerts clear.

#### Step 11: a slow network

This step adds 25 ms of delay on the host-side end of rank 2's veth pair. The
lab runs `tc` inside the kind node container with `docker exec`, so the Pod
needs no extra capability. `docker exec` into a node is root on that machine,
which is why this is a lab tool and not a pattern for a shared node.

```bash
echo "rank 2's eth0 peers with index $(kubectl -n "$NS" exec rank-2 -- cat /sys/class/net/eth0/iflink); on the node that is $V"
docker exec "$NODE" tc qdisc add dev "$V" root netem delay 25ms
docker exec "$NODE" tc qdisc show dev "$V"
kubectl -n "$NS" get pod rank-2 -o jsonpath='capabilities added: {.spec.containers[0].securityContext.capabilities.add}{"\n"}'
```

<!-- gate: output -->

```text
rank 2's eth0 peers with index 12; on the node that is vethcb95d212
qdisc netem 8001: root refcnt 5 limit 1000 delay 25ms seed 589124197309186473
capabilities added: 

TrainCommunicationBound fired 51 s after the fault
# ...
compute seconds per step:
rank 0: 0.067
rank 1: 0.066
rank 2: 0.068
share of the step in each phase:
rank 0 data: 0.015
rank 0 compute: 0.267
rank 0 communicate: 0.718
# ...
rank 1 communicate: 0.722
# ...
rank 2 communicate: 0.711
# ...
alerts firing: TrainCommunicationBound, TrainGoodputLow

check: TrainStraggler stays quiet while the network is slow: ok
the delay is removed; alerts firing: none
```

`capabilities added:` prints nothing, so the Pod has no `NET_ADMIN`. The
delay reached all three ranks, not rank 2 alone: each spent 0.711 to 0.722 of
its step in communicate. Because the slowdown is even, `TrainStraggler` stayed
quiet. The script then deletes the qdisc.

#### Step 12: a starved loader

A control file on the checkpoint volume adds 0.2 s to every rank's data
phase. A file that any rank can write and every rank reads is a lab device,
and the last row of the threats table.

```bash
kubectl -n "$NS" exec rank-0 -- sh -c 'echo "{\"data_delay_s\": 0.2}" > /ckpt/control.json; cat /ckpt/control.json'
```

<!-- gate: output -->

```text
{"data_delay_s": 0.2}

TrainInputBound fired 55 s after the fault
# ...
share of the step in each phase:
rank 0 data: 0.685
rank 1 data: 0.681
rank 2 data: 0.681
compute seconds per step:
rank 0: 0.079
rank 1: 0.075
rank 2: 0.074
stand-in MFU:
0.178
alerts firing: GPUAllocatedIdle, TrainGoodputLow, TrainInputBound

the delay is removed; alerts firing: GPUAllocatedIdle
```

The data share rose from about 0.02 in step 11 to between 0.681 and 0.685 on
every rank, while compute per step stayed near 0.08 s: compute does not move,
and the data share takes over the step. The `GPUAllocatedIdle` alert in this
output is the one from step 9, already firing. The script removes the control
file afterwards.

#### Step 13: the allocated-but-idle GPU

The two Pods of step 9 hold one GPU each, and the stub reports 0.92 on the
GPU of `gpu-busy` and 0.01 on the GPU of `idle-notebook`. The poller that
started at the ConfigMap edit has recorded when `GPUAllocatedIdle` first
fired. Then the script reads the utilisation per GPU and the alert:

```bash
pq 'DCGM_FI_DEV_GPU_UTIL_RATIO' '.data.result | sort_by(.metric.gpu)[] | "gpu \(.metric.gpu) held by \(.metric.namespace)/\(.metric.pod): \(.value[1])"'
pq 'ALERTS{alertname="GPUAllocatedIdle"}' '.data.result[] | "\(.metric.alertname) \(.metric.alertstate) gpu=\(.metric.gpu) pod=\(.metric.namespace)/\(.metric.pod)"'
```

<!-- gate: output -->

```text
step 13 starts 277 s after the edit of the stub's ConfigMap
GPUAllocatedIdle fired 248 s after the ConfigMap edit
# ...
gpu 0 held by p12-24-train/gpu-busy: 0.92
gpu 1 held by p12-24-train/idle-notebook: 0.01
GPUAllocatedIdle firing gpu=1 pod=p12-24-train/idle-notebook

check: GPUAllocatedIdle fires for idle-notebook only: ok
```

The alert fired 248 s after the edit, on the GPU that `idle-notebook` holds
and on no other. Step 13 began 277 s after the edit, so the alert had been
firing for about half a minute, which is why it showed in step 12's list. The
script then deletes the Pod that holds the idle GPU, as a culler or a quota
would, and measures how long the alert takes to clear:

```bash
kubectl -n "$NS" delete pod idle-notebook --wait=false
echo "GPUAllocatedIdle cleared $((SECONDS-T1)) s after the Pod was deleted; alerts firing: $(firing)"
pq 'DCGM_FI_DEV_GPU_UTIL_RATIO{gpu="1"}' '.data.result[] | "gpu \(.metric.gpu) still reports \(.value[1]), held by \(.metric.pod)"'
```

<!-- gate: output -->

```text
the reclaim action, by hand: delete the Pod that holds the idle GPU (a culler or a quota would do this); the stub still reports the GPU idle, but no Pod asks for it now
# ...
GPUAllocatedIdle cleared 13 s after the Pod was deleted; alerts firing: none
gpu 1 still reports 0.01, held by idle-notebook
```

The alert cleared 13 s after the delete. The stub still reports 0.01 for GPU
1, and its series still names `idle-notebook`, although no Pod asks for that
GPU now. The GPU is idle and unheld, which is capacity, not a page. The 0.01
is a value the stub was given, and a real one would say nothing about how many
SMs the kernels used ([NVML definition][nvml]).

#### Step 14: the footprint

This step measures the lab before the hang, with every Pod running. It
answers one question: will a reader's machine hold the lab?

```bash
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' "$NODE"
cat /proc/pressure/memory 2>/dev/null || echo "no /proc/pressure on this host (Linux only)"
docker exec "$NODE" sh -c 'cat /sys/fs/cgroup/memory.peak' | awk '{printf "the node container peak: %.0f MiB\n", $1/1048576}'
docker exec "$NODE" awk '$1 == "anon" || $1 == "file" || $1 == "kernel" {printf "the node container now: %s %.0f MiB\n", $1, $2/1048576}' /sys/fs/cgroup/memory.stat
docker exec "$NODE" crictl stats -o json | jq -r '[.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p12-24-")) | {n: (.attributes.labels["io.kubernetes.pod.name"] | sub("-[0-9a-f]{9,10}-[a-z0-9]{5}$"; "") | sub("-[a-z0-9]{5}$"; "")), m: (.memory.workingSetBytes.value | tonumber)}] | (sort_by(.n)[] | "\(.n): \(.m / 1048576 | round) MiB working set"), "the lab pods together: \(map(.m) | add / 1048576 | round) MiB"'
```

<!-- gate: output -->

```text
p12-24-obs-control-plane: 1.682GiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=14
full avg10=0.00 avg60=0.00 avg300=0.00 total=11
the node container peak: 4180 MiB
the node container now: anon 1530 MiB
the node container now: file 2422 MiB
the node container now: kernel 179 MiB
# ...
prometheus-server: 40 MiB working set
rank-0: 304 MiB working set
rank-1: 307 MiB working set
rank-2: 305 MiB working set
the lab pods together: 985 MiB
```

Docker reports the node container at 1.682 GiB of 15.61 GiB, and memory
pressure is close to zero. The node container peaked at 4180 MiB (4.1 GiB). When the
step read it, 2422 MiB of its memory was file cache, which the kernel can
reclaim. The run does not show where that cache came from. The lab Pods together use 985 MiB. The node and its Pods come to
about 1.7 GiB steady, well inside the 4 GB of free memory the guide asks of a
reader.

#### Step 15 (deliberate): a hang

This step stops one worker so the job hangs, and shows what the alerts and the
Pod phases look like meanwhile. The stop works because a shell is PID 1 of the
container and the worker is its child (see [A hang](#a-hang)). The script
starts four background pollers at the stop, one per alert, so each alert gets
its own time:

```bash
kubectl -n "$NS" exec rank-1 -- sh -c 'kill -STOP $(cat /tmp/worker.pid); grep State /proc/$(cat /tmp/worker.pid)/status'
kubectl -n "$NS" get pods -l app=train -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,EXIT:.status.containerStatuses[0].state.terminated.exitCode
kubectl -n "$NS" logs rank-0 | tail -n 1 | sed -E 's/^t=[0-9.]+ //; s#\[[^]]*/gloo/#[gloo/#'
```

It also reads the step rate, goodput, checkpoint age and `firing` alerts, with
the queries of step 8.

<!-- gate: output -->

```text
State:  T (stopped)

each alert is timed by its own poller, started at the stop:
TrainNoProgress fired 61 s after the stop
TrainRankScrapeFailing fired 44 s after the stop
TrainCheckpointStale fired 91 s after the stop
# ...
steps per second:
rank 0: 0
rank 2: 0
training goodput:
0
age of the newest checkpoint, seconds:
94
alerts firing: TrainCheckpointStale, TrainGoodputLow, TrainNoProgress, TrainRankMissing, TrainRankScrapeFailing

the stop was 92 s ago; the gloo timeout is 150 s, so the other ranks give up soon
# ...
NAME     PHASE     EXIT
rank-0   Failed    1
rank-1   Running   <none>
rank-2   Failed    1
rank=0 collective failed at step=2846: [gloo/transport/tcp/unbound_buffer.cc:78] Timed out waiting 150000ms for recv operation to complete
rank=2 collective failed at step=2846: [gloo/transport/tcp/unbound_buffer.cc:129] Timed out waiting 150000ms for send operation to complete

TrainJobGone fired 195 s after the stop
# ...
alerts firing: TrainJobGone, TrainRankScrapeFailing

check: TrainJobGone fires once no rank reports, though TrainRankMissing and TrainNoProgress cannot: ok
check: the gloo timeout ended the job on the ranks that were not stopped: ok
failed checks: 0
## done
```

[A hang](#a-hang) reads this output. The two Failed Pods are the expected
result of this step.

A trap in the script stops the background pollers and the port-forward, and
removes the kind cluster, the training image and the work directory. The run
the numbers come from is in
[evidence/12-24.txt](../examples/security-lab/evidence/12-24.txt).

### What did not work the first time

Each of these failed in a real run before it was fixed. The `up` label and
the bash 3.2 quoting bug showed up in local debug runs, and none of those runs
is part of the recording.

- SIGSTOP did nothing while python was PID 1, so the lab runs a shell as PID 1
  with python as its child.
- `up` carries no rank label, so the rank now comes from a `pod` label that
  the lab builds from the DNS name.
- A missing-rank test needed the `stale` marker (see
  [A missing rank](#a-missing-rank-and-a-missing-job)).
- The alert-wait helper broke under the bash 3.2 that ships with macOS: an
  escaped quote inside `$( )` inside double quotes made it report "did NOT
  fire" for alerts that had fired.
- The first timing helpers counted from the call, then from a poll that ran
  after other steps, so their numbers were upper bounds: 284 s for the idle
  GPU, and 63 s for three alerts that fired at different times. Background
  pollers that start at the fault now give each alert its own time.
- A review found that a job with no rank left raised no alert, and that the
  network policy had not been shown to refuse anything. The `TrainJobGone`
  rule and the denied request of step 8 came from that.

The lab has no GPU (the utilisation values come from a stub), no NCCL, and
three ranks on one node, so no traffic crosses a real network. Its windows and
timeouts are scaled down, and the MFU is a stand-in. Use the steps to learn
what each alert looks like, not as sizing advice for a real training job.

## Cited, not run

The lab ran gloo on CPU, on one kind node, with three ranks, and its GPU
series came from the stub exporter of [12.12][c1212]. Several things this
chapter says go further than that. Each one below names its source, the reason
it was not run, and what a GPU cluster would run to confirm it.

- **DCGM profiling fields on a real slow job.** The names and IDs are in the
  [DCGM field ID reference][dcgm-fields] and dcgm-exporter's [default counters
  file][dcgm-default], and profiling conflicts with Nsight tools ([feature
  overview][dcgm-overview]). Not run: the stub has none of these series. On a
  GPU node, run the real exporter beside a job with a slow loader and read
  which fields move with step time.
- **High `DCGM_FI_DEV_GPU_UTIL_RATIO` on a job doing little useful work, and
  DCGM's field being NVML's figure.** The definition is NVML's
  ([nvmlUtilization_t][nvml]). The statements that a one-block kernel reads as
  busy, that a spinning collective counts as running and that DCGM reports the
  NVML figure are inferences. Not run: the stub's 0.92 is made up. On a GPU,
  run a kernel that uses one block and compare the figure with the SM and
  tensor fields.
- **NCCL watchdog timeouts, `TORCH_NCCL_ASYNC_ERROR_HANDLING` and Flight
  Recorder dumps.** The values, variables and analyser are on the PyTorch
  [environment variable page][pt-env], in the [tutorial][fr-tutorial] and in
  the [write-up][fr]. Not run: the lab has no NCCL and no GPU. On a GPU job
  with one stopped rank, set each value, force a timeout, analyse the dump and
  check which dump variable the installed version reads.
- **A hang whose process stays alive.** The lab's SIGSTOP freezes the whole
  process. That a hang inside a collective leaves the metrics thread
  answering, so that `TrainRankScrapeFailing` and `TrainRankMissing` stay
  quiet and `TrainNoProgress` leads the alerts that fire, follows from the
  design of
  `train.py` and from the unit test of `TrainNoProgress`. On a GPU job, hold
  one rank before a collective and read `up` and the counters.
- **A slow loader on one rank.** `TrainInputStraggler` is proven by its unit
  test only, because the lab's control file slows every rank. To confirm it,
  slow one node's volume and read the data share per rank.
- **CoreWeave GPU straggler detection.** A product, cited from its [SUNK
  documentation][cw-enable], the [straggler detection page][cw-straggler] and
  the [job monitoring tutorial][cw-monitor]. Not run: it is a hosted feature.
  The pages give no thresholds, and settings can change, so the chapter states
  none.
- **Phase timers on a GPU, and overlapped communication.** The lab's
  per-phase split is a gloo and CPU stand-in. On a GPU the timers need CUDA
  events or a synchronise, or the profiler ([CUDA semantics][pt-cuda]), and
  DDP overlaps the all-reduce with backward, so only the exposed part shows as
  communicate ([DDP design notes][pt-ddp]). Not run: the lab has no GPU. On a
  GPU job, time the phases with events and compare the communicate share with
  a profiler trace.
- **Rank discovery with many training jobs.** The lab scrapes one job through
  three DNS names. A `PodMonitor`'s `jobLabel` and a Prometheus relabel rule
  are cited from the [Prometheus Operator API reference][prom-op-api]. Not run: with two jobs, check that the median and
  world-size rules do not mix their ranks.
- **GPUs requested through DRA or a MIG resource name.** The idle-GPU join
  reads `nvidia_com_gpu` requests only. Not run: the lab has neither. A Pod
  that gets its GPU from a DRA claim ([12.11][c1211]) or asks for a MIG name
  such as `nvidia.com/mig-1g.5gb` has no matching series, so the rule never
  fires for it; it needs its own request series or another selector.
- **GPU memory failures.** `OOMKilled`, CUDA out of memory and the KV cache
  are [12.17][c1217-oom]'s: it holds the triage table and the case where
  lowering `--gpu-memory-utilization` backfires. They are not repeated here
  and the lab does not run them.
- **MFU against a datasheet peak.** Defined in [12.22][c1222-mfu]; the
  [PaLM paper][palm] introduced it. On a GPU run, divide the achieved model
  FLOP/s by the card's datasheet peak.
- **`tc netem` against RDMA or InfiniBand, and more than three ranks or one
  node.** The [tc-netem manual][netem] documents the qdisc on a kernel
  network device. Not run: RDMA bypasses the kernel network stack, so the
  qdisc would not see that traffic. On a real fabric, inject the equivalent
  fault at the fabric and read the same phase shares.
- **A real dcgm-exporter adding `namespace`, `pod` and `container` labels.**
  The stub gets them from a Prometheus relabel rule, as [12.08][c1208] does.
  On a GPU node, deploy the real exporter with its Kubernetes mapping and
  check that the rule joins without the relabel.

## Production notes

> **In production:** the rate window must hold at least four scrapes and
> several steps. The scrape interval does not have to be shorter than a step,
> because a counter accumulates between scrapes: the lab scrapes every 5 s a job
> whose steps take about a tenth of a second. Use a 15 s scrape and windows of
> minutes. A window shorter than a step reads zero on a slow rank for reasons
> that have nothing to do with a fault.

> **In production:** choose the `for:` duration of each alert from two limits.
> It must outlast a missed scrape, so one slow scrape does not page anyone. For
> `TrainNoProgress` it must also be short enough to fire before the process
> group timeout ends the job: the rate window plus `for` must be less than the
> timeout minus the slack you need, so use about `[2m]` and 2m against NCCL's
> 10-minute default. Keep the 5 to 10 minute holds for the straggler and
> goodput alerts, which gain from waiting. In the lab `TrainRankScrapeFailing` fired 44 s after the stop,
> `TrainNoProgress` at 61 s and `TrainCheckpointStale` at 91 s, and the ranks
> failed when the 150 s gloo timeout passed.

> **In production:** the rules group `by (job)`, and `job` has to mean one
> training job. The lab gets that for free: one scrape job, `train`, covers the
> only job in the cluster. A real platform runs many. Discover the rank Pods
> with `kubernetes_sd_configs` or a `PodMonitor`, and set the `job` label from
> a stable Pod label that every rank of one training job shares (a
> `PodMonitor`'s `jobLabel` field takes the job name from a Pod label, per the
> [API reference][prom-op-api]; a relabel rule with `target_label: job` does the
> same). Otherwise the median, world-size and straggler rules mix the ranks of
> different jobs. Then change the hard-coded `up{job="train"}` in
> `TrainRankScrapeFailing` to a selector over those jobs. Here `job` is the
> training job's identity, not the Prometheus scrape job's name.

> **In production:** every metric here carries a `rank` label, so series grow
> with the world size. Keep per-rank labels to what the alerts read, and add no
> labels for the Pod's UID or for values that change on every restart.

> **In production:** route the alerts through the paths in [06.08][c0608].
> A job-level progress alert and a rank-level scrape alert go to the same
> owner with different severity, as in the rules file: `TrainNoProgress` and
> `TrainJobGone` are critical and `TrainRankScrapeFailing` is a warning. The
> rank alert names a Pod that someone must replace. Alert on phase shares, not
> on one rank's step time, which is the same on every rank.

> **In production:** run Flight Recorder with a buffer and with dump on
> timeout, as Meta reports doing on most of its training stacks ([blog][fr]).
> Point the dump at the `emptyDir` mount from the baseline, because the root
> filesystem is read-only, and treat it as sensitive: it holds call stacks and
> tensor sizes. The lab ran gloo and did not exercise it.

> **In production:** set the checkpoint-age alert from the interval you chose
> in [12.21][c1221-interval], and check the hardware alerts of [12.12][c1212]
> first when one rank is slow. An idle GPU needs an owner and an expiry: name
> the owner from the Pod's labels, and set a date after which the allocation
> is reclaimed or the exception lapses.

## Quick Reference

**The rules.** The alerts are in the table under
[Rules, each with a unit test](#rules-each-with-a-unit-test), and the
expressions are in `training-alerts.rules.yml` and `gpu-efficiency.rules.yml`.

**Commands.**

```bash
promtool check rules training-alerts.rules.yml gpu-efficiency.rules.yml
promtool test rules training-alerts.test.yaml gpu-efficiency.test.yaml
# in place, server 1.33 or later: kubectl patch pod POD --subresource resize --patch '{...}'
# on a node you may debug, never from the Pod:
tc qdisc add dev "$VETH" root netem delay 25ms
tc qdisc del dev "$VETH" root
```

**Environment variables.** `TORCH_NCCL_ASYNC_ERROR_HANDLING` (0 to 3, default
3), `TORCH_NCCL_TRACE_BUFFER_SIZE` (0 disables Flight Recorder),
`TORCH_NCCL_DUMP_ON_TIMEOUT` (needs a buffer above 0) and the dump file
variable, which the PyTorch pages name differently (see
[The GPU forms](#the-gpu-forms-of-the-same-faults)).

**Checklist.**

- Each rate window holds at least four scrapes and several steps. The scrape
  interval itself may be longer than a step.
- Each alert has a `for:` duration longer than a missed scrape and shorter
  than the process group timeout.
- Per-rank labels are limited to what the alerts read, every alert routes to
  an owner in [06.08][c0608], and alerts compare phase shares, not one rank's
  step time.
- A job that vanishes completely has an alert of its own (`TrainJobGone`).
- The metrics port is open to Prometheus only, under default-deny, and a
  Pod outside the group has been seen to time out.
- Flight Recorder has a buffer and dump on timeout, with the dump on a
  writable volume that has the access of the logs.
- The idle-GPU rule names an owner and an expiry.
- Node-level fault injection is done by whoever may debug the node, on a
  disposable cluster, and never by giving a Pod `NET_ADMIN`.

## Test your understanding

1. **Security.** Why does the lab run `tc` from inside the kind node container
   rather than from a Pod, and what does `docker exec` into a node imply?

    <details><summary>Show answer</summary>

    The qdisc must sit on the host-side end of the veth pair, in the node
    container's network namespace, and attaching it takes `NET_ADMIN`. The
    lab's Pods drop every capability (step 11 printed `capabilities added:`
    with nothing after it). `docker exec` into a node means the caller can
    reach the Docker daemon, which is root on the machine: acceptable on a
    disposable lab cluster and never on a shared node. In production,
    node-level changes go through whoever may debug nodes ([19.03][c1903]).

    </details>

2. **Step time.** Why does every rank show the same step time in this lab, and
   what does that mean for the alerts you write?

    <details><summary>Show answer</summary>

    The all-reduce is a barrier. Every rank's step ends when the last rank's
    gradients arrive, so a per-rank step time alert compares equal numbers and
    says nothing about which rank is slow. Alert on the phase split and on
    compute and data seconds per step.

    </details>

3. **Slow node or slow network.** A job's phase shares show the compute share
   rising on one rank while the communicate share rises on the others. Is
   that a slow node or a slow network? What would the shares look like for
   the other case?

    <details><summary>Show answer</summary>

    A slow node shows its own compute rising, and the other ranks show their
    communicate share rising while they wait for it. A slow network leaves
    compute flat and equal on every rank and raises the communicate share on
    all of them. Check which rank's compute moved before you decide, and check
    the data phase too: a slow loader on one rank also makes the others wait,
    and `TrainInputStraggler` names it.

    </details>

4. **SIGSTOP on PID 1.** Why does the lab keep a shell as PID 1 and run the
   worker as its child? What does a hang look like in `kubectl get pods`, and
   in the metrics if the process stayed alive?

    <details><summary>Show answer</summary>

    The kernel ignores SIGSTOP sent to PID 1 from inside its own PID
    namespace. With a shell as PID 1 and the worker as its child, the signal
    reaches the worker. A hang looks like `Running` with no exit code, which
    is what rank 1 showed in step 15, and the other ranks stay `Running` until
    the gloo timeout turns them to `Failed`. `kubectl get pods` cannot show the
    hang itself. If the process stayed alive, `up` would stay 1 and every
    counter would be flat. `TrainRankScrapeFailing` and `TrainRankMissing`
    stay quiet, so no alert names a rank. `TrainNoProgress` is the one that
    says the job is hung, and it names the job; `TrainGoodputLow` and
    `TrainCheckpointStale` follow it.

    </details>

5. **Utilisation.** A GPU reads 92 percent utilisation for an hour. What can
   it still waste, and which fields would tell you?

    <details><summary>Show answer</summary>

    Utilisation counts the time at least one kernel was running, not how many
    SMs were busy, so a GPU at 92 percent can use a small part of itself (an
    inference, not run here). The profiling fields (SM, occupancy, tensor
    pipe, DRAM) say how much of the hardware was used, and the phase split says
    where the step time went.

    </details>

6. **The idle rule.** Why does the idle-GPU rule join kube-state-metrics
   series, when the GPU series already exist?

    <details><summary>Show answer</summary>

    The DCGM series identify the GPU, not the Pod that asked for it, and a GPU
    that no Pod holds is capacity, not a waste. The request series keeps only
    GPUs held by a Pod that asked for one, and names that Pod. After the Pod was
    deleted in step 13 the alert cleared within seconds while the stub still
    reported 0.01.

    </details>

7. **A missing job.** Every rank of a job is deleted. Which of
   `TrainRankMissing`, `TrainNoProgress` and `TrainJobGone` fires, and why?

    <details><summary>Show answer</summary>

    Only `TrainJobGone`. `TrainRankMissing` counts the ranks that report and
    compares the count with the world size, but with no rank reporting there is
    no count, so it returns nothing. `TrainNoProgress` takes a rate over series
    that no longer exist, so it returns nothing too. `TrainJobGone` keeps the
    world size of the last 10 minutes `unless` a step counter exists. Step 15
    ends this way.

    </details>

### Answers

Each answer is in the fold-out under its question.

## Further reading

- [Prometheus unit testing for rules][promtool-unit]: `promtool test rules`
  and the `input_series` syntax used in this chapter's unit tests.
- [PyTorch distributed][pt-dist] and the [NCCL environment
  variables][pt-env]: process group timeouts and the `TORCH_NCCL_*` settings.
- [Flight Recorder tutorial][fr-tutorial] and the
  [Flight Recorder write-up][fr]: traces, dumps and the desync finding.
- [DCGM field IDs][dcgm-fields], the [DCGM feature overview][dcgm-overview]
  and [NVML utilization][nvml]: profiling series and what utilisation
  measures.
- [In-place Pod resize, GA][resize-blog] and [tc-netem(8)][netem]: the two
  fault injections.
- [CoreWeave straggler detection][cw-straggler]: a managed version of the
  straggler check, for SUNK clusters only.
- [PaLM: Scaling Language Modeling with Pathways][palm]: the definition of
  MFU.
- Betsy Beyer, Chris Jones, Jennifer Petoff and Niall Murphy (eds.), Site
  Reliability Engineering: How Google Runs Production Systems, O'Reilly, 2016.
  Chapter 6, "Monitoring Distributed Systems", on alerting on symptoms and
  keeping a signal for each of them, which is the shape of the rules in this
  chapter.
- [12.21][c1221]: training goodput and the checkpoint interval, and
  [Drill 5][c1221-drill5], the same hang with its recovery.

[c0206]: ../02-networking/06-network-policies.md
[c0601]: ../06-production-readiness/01-observability-metrics.md
[c0608]: ../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md
[c1202]: 02-gpus-and-accelerators.md
[c1205]: 05-notebooks-and-interactive.md
[c1208]: 08-ml-platform-cost-and-mlops.md
[c1211]: 11-dynamic-resource-allocation.md
[c1212]: 12-gpu-fleet-operations.md
[c1213]: 13-operating-an-inference-engine.md
[c1216]: 16-sharing-a-gpu-fleet.md
[c1217-oom]: 17-serving-a-model-on-several-gpus.md#three-failures-that-all-say-out-of-memory
[c1217-host]: 17-serving-a-model-on-several-gpus.md#oomkilled-the-host-memory-limit
[c1217-cuda]: 17-serving-a-model-on-several-gpus.md#cuda-out-of-memory-the-process-mid-run
[c1217-kv]: 17-serving-a-model-on-several-gpus.md#the-kv-cache-that-cannot-be-allocated-the-engine-at-start
[c1221]: 21-training-that-survives-failure.md
[c1221-goodput]: 21-training-that-survives-failure.md#training-goodput-defined-once
[c1221-interval]: 21-training-that-survives-failure.md#how-often-the-young-and-daly-interval
[c1221-drill5]: 21-training-that-survives-failure.md#drill-5-a-hung-rank
[c1222]: 22-collectives-parallelism-and-the-gpu-fabric.md
[c1222-mfu]: 22-collectives-parallelism-and-the-gpu-fabric.md#wall-clock-and-mfu-defined-once
[c1901]: ../19-running-kubernetes-yourself/01-kubelet-configuration-and-eviction.md
[c1902]: ../19-running-kubernetes-yourself/02-cgroups-throttling-and-pressure.md
[c1903]: ../19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51097409192
[nvml]: https://docs.nvidia.com/deploy/nvml-api/api/structnvmlUtilization__t.html
[pt-dist]: https://docs.pytorch.org/docs/2.15/distributed.html
[pt-env]: https://docs.pytorch.org/docs/2.15/torch_nccl_environment_variables.html
[pt-cuda]: https://docs.pytorch.org/docs/2.15/notes/cuda.html#asynchronous-execution
[pt-ddp]: https://docs.pytorch.org/docs/2.15/notes/ddp.html#internal-design
[prom-op-api]: https://prometheus-operator.dev/docs/api-reference/api/
[fr]: https://pytorch.org/blog/flight-recorder-a-new-lens-for-understanding-nccl-watchdog-timeouts/
[fr-tutorial]: https://docs.pytorch.org/tutorials/unstable/flight_recorder_tutorial.html
[dcgm-fields]: https://docs.nvidia.com/datacenter/dcgm/latest/dcgm-api/dcgm-api-field-ids.html
[dcgm-default]: https://github.com/NVIDIA/dcgm-exporter/blob/main/etc/default-counters.csv
[ctr484]: https://raw.githubusercontent.com/NVIDIA/dcgm-exporter/4.8.4/etc/default-counters.csv
[dcgm-overview]: https://docs.nvidia.com/datacenter/dcgm/latest/user-guide/feature-overview.html
[cw-enable]: https://docs.coreweave.com/products/sunk/optimize_workloads/enable-gpu-straggler-detection
[cw-straggler]: https://docs.coreweave.com/products/sunk/manage_sunk/straggler-detection
[cw-monitor]: https://docs.coreweave.com/products/sunk/tutorials/train-on-sunk/4-monitor-jobs
[resize-blog]: https://kubernetes.io/blog/2025/12/19/kubernetes-v1-35-in-place-pod-resize-ga
[resize-task]: https://kubernetes.io/docs/tasks/configure-pod-container/resize-container-resources/
[netem]: https://man7.org/linux/man-pages/man8/tc-netem.8.html
[kind-dockerfile]: https://github.com/kubernetes-sigs/kind/blob/main/images/base/Dockerfile
[netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[ksm-pod]: https://github.com/kubernetes/kube-state-metrics/blob/main/docs/metrics/workload/pod-metrics.md
[promtool-unit]: https://prometheus.io/docs/prometheus/latest/configuration/unit_testing_rules/
[palm]: https://arxiv.org/abs/2204.02311
