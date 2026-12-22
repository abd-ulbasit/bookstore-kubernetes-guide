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
- say which of four shapes a set of per-rank numbers points to: a slow
  node, a slow network, a starved loader, or a hang
- name the control for each threat this kind of watching adds
- say why a counter that stops on every rank is a hang and not a slow rank
- read a promtool unit test, and say why a missing-rank test has to end its
  series with the `stale` marker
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
The DCGM profiling fields, the NCCL watchdog and the step times of a real job
are cited to their upstream sources wherever the text relies on them, and
the end of the chapter lists them under Cited, not run. GPU memory failures
(`OOMKilled`, CUDA out of memory, a KV cache that cannot be allocated) are
[12.17][c1217-oom]'s and are linked, not repeated.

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

Nothing in `kubectl get pods` shows either fault. In the hang of lab step
15 the Pods stay `Running` until the gloo timeout ends two of them, and the
stopped rank is the one that still reads `Running` afterwards. Every wasted
minute is a minute of GPU time ([12.08][c1208] covers the cost side), so the
signal has to come from the job's own metrics.

When one rank stops, the others wait. PyTorch's default timeout for
`init_process_group` is 10 minutes for NCCL and 30 minutes for other backends,
per the [distributed documentation][pt-dist]. The NCCL watchdog that enforces
it is a PyTorch thread, not part of the NCCL library. A longer timeout does not
fix the usual cause. The [Flight Recorder write-up][fr] reports that Meta found
most watchdog timeouts to be collective desync, not slowness. It also lists
CPU-side stalls, such as data loading and checkpointing, as a cause of timeouts
on the other ranks. A starved loader and a hang therefore end in the same
alert. The lab sets its gloo timeout to 150 s.

Managed stacks sell this as a feature. CoreWeave's straggler detection, part of
its SUNK Mission Control, is one example, per its [docs][cw-enable]. Those pages
are partly behind a login, so this chapter names the product and states no
thresholds of its own.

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
- **Starved loader.** The data phase grows on every rank that is fed too
  slowly. Each rank waits before it computes.
- **Hang.** The step counter stops on every rank. No phase is large, because
  nothing moves.

The lab's slow-node run shows the first shape. At lab step 10, rank 1 lost
three quarters of its CPU in place, with no restart. Its compute took 0.254 s
per step, against 0.064 s on ranks 0 and 2. Rank 1 spent 0.855 of its step
computing. Ranks 0 and 2 spent 0.768 of theirs in communicate, waiting for
it. The `TrainStraggler` alert fired 49 s after the fault and named rank 1
only.

The rules behind those numbers are named for what they compute:
`job_rank:train_compute_seconds_per_step:ratio` gives compute seconds per step,
and `job_rank_phase:train_phase_share:ratio` gives the share of a step in each
phase. Steps per second come from a rate over `train_steps_total`. Goodput and
MFU are defined in [12.21][c1221] and [12.22][c1222] and are not repeated here.
The recording rules `job:train_goodput:ratio` and `job:train_mfu:ratio` are read
the same way. In the same lab step, goodput read 0.357 and MFU 0.193 with the
straggler present.

A hang is the simplest shape to read and the most dangerous to miss. Steps per
second fall to zero on every rank at once. `TrainNoProgress` covers that
counter. `TrainRankMissing` covers a rank that stops reporting. Neither needs a
phase breakdown to fire, and neither should wait for a human to notice a flat
line on a dashboard.

Labels stay at rank and phase. A series with a Pod UID, a step number or a
batch ID as a label gets a new series for every value, and Prometheus holds
them all in memory. [06.01][c0601] covers why cardinality is the failure
mode.

## Threats and controls

The threats here belong to watching a job, not to the job's containers. Each
row is a way the watching can become the weak point.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| Any Pod can read the metrics port on each rank | Both namespaces are `restricted` and under default-deny. The one allow is the scrape path from Prometheus to the rank port (lab step 5) | [02.06][c0206] |
| A Pod is given `NET_ADMIN` so it can inject network faults | Faults run from the node, not from a Pod. Pod capabilities stay empty (`drop: ["ALL"]`), and lab step 11 prints them. `docker exec` on a node runs as root on that machine, so the node is the boundary | [19.03][c1903] |
| Unbounded labels exhaust Prometheus | Rank and phase are the only labels on the step series. No Pod UID, step number or batch ID | [06.01][c0601] |
| A silent hang looks like an idle job | `TrainNoProgress` and `TrainRankMissing` alert on a counter that stops. The gloo or NCCL timeout then ends the job | [12.21][c1221] |
| Flight Recorder dumps hold call stacks and tensor sizes | The [write-up][fr] says each dump records collective type, input and output dtype and size, and the call stack. Treat dumps as sensitive: keep them on a volume the job owns, out of logs and issue trackers, and delete them when the investigation ends | [Flight Recorder write-up][fr] |
| A control file shared by the ranks lets one Pod slow its peers | Lab only. Lab step 12 writes a control file on the checkpoint volume so the lab can slow every rank's loader. A real job must not share a file like this | Not a pattern to copy |

## Diagrams

### A step in three phases (ASCII)

The bars show the shares of one step from lab step 10, with rank 1 slowed.
Each character is 2 percent of the step, so the bars are rounded.

```
One step on three ranks, by share of the step (lab step 10, rank 1 slowed)
D = data, C = compute, W = communicate (waiting in the all-reduce)
1 character = 2 percent of the step; bars are rounded, not exact

rank 0  DCCCCCCCCCCCWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWW
rank 1  DDCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCWWWWW
rank 2  DCCCCCCCCCCCWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWW

compute seconds per step: rank 0 0.064, rank 1 0.254, rank 2 0.064
```

Read the middle bar first. Rank 1 is almost all compute. The two bars with the
long W segments are the ranks waiting for it. Removing the slow compute on
rank 1 shrinks those waits.

### From the job to the page (Mermaid)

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
  prom --> alerts["alerts: TrainStraggler, TrainNoProgress, ..."]
  alerts --> act["operator action"]
```

The arrows show the direction of data. Nothing on this path writes back into
the job. The only write path in the lab is the control file of lab step 12,
which is lab only.

## What a training job exports

The lab's training script is
[`train.py`](../examples/bookstore/ml/observed-train/train.py), in the
`observed-train` directory. It runs a training loop on CPU and serves its own
metrics from a thread in the same process. The HTTP server is the standard
library's, and the script uses no client library, so the hash-pinned image
needs nothing new. Nothing in the job pushes to Prometheus. Prometheus comes
to the job and reads it.

That design has one consequence to keep in mind. A process stopped with
SIGSTOP stops all of its threads, the metrics thread included. The scrape
gets no answer, so a hang shows up as a failed scrape. The hang rules below
depend on that.

### The metrics, one reason each

Every series carries a `rank` label, and Prometheus adds `job`. The script
exports these names:

- `train_step_seconds`, a histogram of the wall time of each step. Its
  buckets give the step-time distribution, and the median step time comes
  from them.
- `train_steps_total`, the step counter. Its rate is steps per second. A rank
  whose counter stops moving has stopped making progress.
- `train_step`, the step number the rank has reached.
- `train_samples_total`, the number of samples seen. The MFU rule reads its
  rate.
- `train_phase_seconds_total{phase}`, the seconds spent in each phase of a
  step. The `phase` label takes `data`, `compute` and `communicate`. Most of
  the rules compare these three.
- `train_world_size`, the number of ranks the job was started with. The
  missing-rank rule needs it to know how many ranks to expect.
- `train_checkpoint_interval_seconds`, the interval the job checkpoints at.
- `train_checkpoint_last_success_timestamp_seconds` and
  `train_checkpoint_seconds`, the Unix time of the last finished checkpoint
  and how long it took. Only rank 0 writes checkpoints, so only rank 0
  exports these two.
- `train_flops_per_sample`, the floating-point work for one sample, taken as
  6 times the parameter count (the count of [12.22][c1222]).
- `train_peak_flops_per_second`, the peak rate of the rank. On the lab's CPU
  it is measured with a matrix multiply when the rank starts, so it is a
  stand-in and not a GPU's datasheet peak.
- `train_reference_step_seconds`, the median step time of steps 20 to 119,
  taken as the healthy step time. Goodput is measured against it.

The labels stay at `rank` and `phase`. Step 8 of the lab prints rank 1's
scrape: 27 lines that start with `train_`, and `promtool check metrics`
exits 0 on it, so the exposition is well formed.

### One Prometheus, every rank

The ranks run behind a headless Service named `train`, and each Pod sets
`hostname` and `subdomain`, so each rank has its own DNS name. Prometheus
finds them with `dns_sd_configs`, one name per rank, and copies the Pod's
name out of `__meta_dns_name` into a `pod` label. `up` carries no `rank`
label of its own, so without that relabel an alert on a failed scrape could
not say which rank. This is the scrape job, as a fragment of
`prometheus.yml`:

```yaml
scrape_configs:
  - job_name: train
    dns_sd_configs:
      - names:
          - rank-0.train.p12-24-train.svc.cluster.local
          - rank-1.train.p12-24-train.svc.cluster.local
          - rank-2.train.p12-24-train.svc.cluster.local
        type: A
        port: 9100
        refresh_interval: 5s
    relabel_configs:
      - source_labels: [__meta_dns_name]
        regex: '(rank-[0-9]+)\..*'
        target_label: pod
```

The scrape interval is 5 s. The lab waits until every rank has run 400 steps,
then 75 s more, so each 30 s window holds healthy data and the step-time
reference exists. Step 8 shows `up` with one series per rank.

## Rules, each with a unit test

The rules live in `training-alerts.rules.yml`, next to their unit tests in
`training-alerts.test.yaml`. Prometheus loads the 13 rules in that file as two
groups: `train-signals` with 5 recording rules, and `train-alerts` with 8
alerts. The idle GPU rule is in its own file, `gpu-efficiency.rules.yml`,
with its test in `gpu-efficiency.test.yaml`.

The lab's windows are 30 s, so a test reaches a firing alert in about a
minute of fake time. A production job should use different values: scrape
every 15 s, average over 5 m windows, and hold each alert for 5 to 10 minutes
(`for`) before it fires, so one slow step or one missed scrape does not page.
The 30 s values are for the lab only.

| Alert | Fires when | Severity |
|---|---|---|
| `TrainRankScrapeFailing` | a rank's `up` is 0 | warning |
| `TrainRankMissing` | fewer ranks report than `train_world_size` says | critical |
| `TrainStraggler` | a rank computes over 1.5 times the median per step | warning |
| `TrainCommunicationBound` | the median communicate share is over 0.5 and compute is even | warning |
| `TrainInputBound` | the median data share is over 0.4 | warning |
| `TrainNoProgress` | no rank's step counter moves | critical |
| `TrainCheckpointStale` | the newest checkpoint is over 3 intervals old | warning |
| `TrainGoodputLow` | training goodput is under 0.5 | warning |

Each one holds for 30 s in the lab. The full expressions are in the Quick
Reference.

### Recording rules first

The alerts read the recording rules, so the recording rules come first. Each
one has a name that says what it holds.

- `job_rank_phase:train_phase_share:ratio` is the share of each step spent in
  each phase, for each rank. The three shares of a rank add up to 1.
- `job_rank:train_compute_seconds_per_step:ratio` is the compute seconds per
  step, for each rank.
- `job:train_goodput:ratio` is steps per second times the healthy step time,
  for the whole job. It is the ratio of
  [Training goodput, defined once][c1221-goodput], with the healthy step
  time as the reference. The request goodput in [12.13][c1213] is a
  different measure, and this rule does not compute it.
- `job:train_mfu:ratio` is the achieved FLOP/s of the ranks over their
  peak, from `train_flops_per_sample` and `train_peak_flops_per_second`. On
  the lab's CPU the peak is a stand-in, so the value does not describe a
  GPU. The definition is in [Wall-clock, and MFU defined once][c1222-mfu].

Step 8 reads these from the healthy job. The three ranks are within 4 percent
of each other on compute seconds per step (0.080 to 0.083), and that is the
baseline the straggler and communication rules are measured against.

### A straggler

`TrainStraggler` divides each rank's compute seconds per step by the median
of the job's ranks, and fires above 1.5. It does not compare step times,
because in a synchronous job every rank's step time is the same, as the
mental model says. It compares the compute phase, where a slow rank shows.

The median is the reason for the quantile. The straggler drags a mean toward
itself, and with three ranks the median is still a healthy rank, so the ratio
is the slow rank's slowdown. With two ranks the median is the mean of the
two, and a rank has to compute more than three times as long as its peer to
pass 1.5. The rule needs at least three ranks to be useful.

The unit test builds this case from series that promtool writes out. Time
starts at 0 and a sample arrives every 5 s, and the fault starts at 60 s,
after 12 samples. This is a fragment of the first case in
`training-alerts.test.yaml`. The data and communicate series and the third
rank follow the same pattern as the ones shown:

```yaml
tests:
  - name: one rank that computes five times as long fires TrainStraggler for that rank only
    interval: 5s
    input_series:
      - series: 'train_steps_total{job="train",rank="1"}'
        values: '0+50x12 616.6+16.6x86'
      - series: 'train_phase_seconds_total{job="train",rank="0",phase="compute"}'
        values: '0+2.5x12 30.83+0.83x86'
      - series: 'train_phase_seconds_total{job="train",rank="1",phase="compute"}'
        values: '0+2.5x12 34.15+4.15x86'
    alert_rule_test:
      - eval_time: 70s
        alertname: TrainStraggler
        exp_alerts: []
      - eval_time: 2m
        alertname: TrainStraggler
        exp_alerts:
          - exp_labels:
              severity: warning
              job: train
              rank: 1
            exp_annotations:
              summary: Rank 1 computes 5 times as long per step as the median rank.
```

Read the numbers. Each rank finishes 50 steps per sample for the first 60 s
(10 steps per second), then 16.6 steps per sample (about 3.3 per second). In
the same samples, rank 0 adds 0.83 s of compute and rank 1 adds 4.15 s: 0.05
and 0.25 s per step, a ratio of 5. At 70 s, 10 s into the fault, the rule has
not yet held for its 30 s, so the test expects no alert. At 2 minutes it
fires, for rank 1 only.

The syntax is in the [Prometheus unit testing guide][promtool-unit]. In
`input_series`, `a+bxn` gives a series that starts at `a` and adds `b` for
`n` steps, `_` is a missing sample, and `stale` is a stale marker.

### A missing rank

`TrainRankMissing` counts the ranks that report `train_steps_total` and
compares the count with the largest `train_world_size` seen in the last 10
minutes. `TrainRankScrapeFailing` is the sibling: the target exists and does
not answer. One alert names the rank whose scrape fails, the other says how
many are gone.

Its unit test has to make the series stop in a way promtool understands.
Prometheus does not drop a series the moment it stops reporting: a query
still finds the last sample for the 5-minute staleness lookback. A test whose
rank 2 series simply end therefore proves nothing about the rank going
quiet. promtool 3.16.0 behaved this way in the lab, so the test ends rank 2's
series with `stale` (`'0+50x12 stale'`), which marks the series stale at
that sample.

### Communication-bound and input-bound

Two alerts read the phase shares, and they tell apart a job that waits on the
network from a job that waits on its input.

`TrainCommunicationBound` fires when the median communicate share is above
0.5 and the compute spread is below 1.3, that is, the slowest rank's compute
per step over the fastest rank's. The second condition matters. When every
rank computes alike and all of them wait in the all-reduce, the job is bound
by communication and no single rank is slow. A straggler also makes the other
ranks wait, but then the compute times differ, and this alert stays quiet.
The unit test for it checks both halves: every rank in the all-reduce,
all computing alike, fires `TrainCommunicationBound` and not
`TrainStraggler`.

`TrainInputBound` fires when the median data share is above 0.4. The data
phase is the loader handing over a batch, so a starved loader shows here.

The healthy job in step 8 is far from both. Its communicate shares run from
0.185 to 0.215 and its data shares from 0.045 to 0.047.

A slow loader and a hang can look alike on the other ranks, because the
ranks that wait for the stalled one may time out in the collective. The
[Flight Recorder write-up][fr] lists CPU-side stalls, such as data loading
and checkpointing, as a cause of watchdog timeouts on the other ranks. That
is why the input and hang alerts read different series, and why a stalled
loader is not a reason to skip the hang alert.

### No progress: the hang

`TrainNoProgress` fires when the largest per-rank rate of
`train_steps_total` is 0, that is, when no rank finishes a step. A crawl is
not a hang: the unit test for it includes a counter that crawls and expects
no alert. The signal that the job stopped is the counter, not a slow rate.

A process stopped with SIGSTOP is the clearest case, and the lab uses it. The
metrics thread stops with the process, the scrape fails, and the `up` series
for that rank goes to 0, so `TrainRankScrapeFailing` is the alert that names
the rank and `TrainNoProgress` names the job.

PyTorch's collective timeout is the backstop. The default for
`init_process_group` is 10 minutes for NCCL and 30 minutes for other
backends, per the [PyTorch distributed docs][pt-dist]. The lab sets a gloo
timeout of 150 s, so the job ends inside the run and the rules are tested on
a short clock. The alert has to fire well before the timeout, or it is only
a report of what the timeout already did.

### Checkpoint age

The job exports the time of its last good checkpoint and the interval it
checkpoints at. `TrainCheckpointStale` fires when the age is more than 3
times the exported interval. Step 8 shows a healthy job: the newest
checkpoint was 3 s old, against an interval of 20 s, so the threshold is
60 s. The 20 s is a value chosen so a short run can show the alert. The
interval of a real job comes from the Young and Daly formula, which
[12.21][c1221-interval] covers. A stale checkpoint and a wrong interval are
different faults, and this rule catches the first.

### The goodput floor, and an MFU rule

`TrainGoodputLow` fires when `job:train_goodput:ratio` is below 0.5. The
healthy job in step 8 reads 0.973, well above that floor. Under the slow node
it fell to 0.357, under the floor, and the alert fired with the straggler
alert.

MFU has a recording rule and no alert. The value on the lab's CPU is 0.53 on
the healthy job, against a stand-in peak. Read it as a check that the
arithmetic works, and as a number that moves when the job slows. It is not a
utilisation figure for hardware. The definition of MFU, and the reason it
needs a real peak, are in [12.22][c1222-mfu].

### Unit tests with promtool

`promtool check rules` catches syntax problems before any test runs, and
`promtool test rules` runs the cases. The 8 cases of
`training-alerts.test.yaml` cover the straggler, the network (a slow link,
which is the communication-bound alert), the input, the hang, the missing
rank, the stale checkpoint, goodput and MFU. The second file holds one idle
GPU case. Step 2 runs both files and counts the cases, 8 and 1, and step 3
runs one test on purpose to show that a test can fail. The stub DCGM
exporter and the layout of these tests follow [12.12][c1212]. For the
production side of the same alerts, see [06.08][c0608].

## Telling the faults apart

When a training job slows down, four faults look alike from the top: the job
runs slower, goodput falls and a dashboard turns red. They differ in where
the time goes. The lab injects each one into the three-rank job and reads the
per-rank numbers that tell them apart. The commands and the captured output
are in the hands-on steps 10 to 15. This section reads the results.

Each rank splits every step into three phases. Data is the loader handing
over a batch. Compute is the forward and backward work. Communicate is the
collective that combines gradients across ranks. The lab exports the share of
each phase, and the compute seconds per step. Goodput and MFU are defined in
[12.21][c1221-goodput] and [12.22][c1222-mfu].

The first table is the shape of each fault, per rank, from the lab run. A
dash means the lab did not print that number for that fault.

| Fault | Compute s per step (rank 0, 1, 2) | Communicate share (rank 0, 1, 2) | Data share (rank 0, 1, 2) |
|---|---|---|---|
| Healthy job (step 8) | 0.083, 0.080, 0.082 | 0.185, 0.215, 0.193 | 0.047, 0.045, 0.047 |
| Slow node (step 10) | 0.064, **0.254**, 0.064 | **0.768**, 0.105, **0.768** | 0.016, 0.040, 0.017 |
| Slow network (step 11) | 0.073, 0.074, 0.073 | **0.706, 0.700, 0.703** | 0.015, 0.017, 0.020 |
| Starved loader (step 12) | 0.082, 0.082, 0.080 | - | **0.669, 0.666, 0.665** |
| Hang (step 15) | - | - | - |

The second is how fast the job went and what fired first. The time is
counted from the moment the fault went in.

| Fault | Steps per second | Goodput | Stand-in MFU | First alert |
|---|---|---|---|---|
| Healthy job | 9.24, 9.2, 9.28 | 0.973 | 0.53 | none |
| Slow node | 3.4, 3.4, 3.36 | 0.357 | 0.193 | `TrainStraggler`, 49 s |
| Slow network | 3.84, 3.8, 3.8 | - | - | `TrainCommunicationBound`, 55 s |
| Starved loader | - | - | 0.185 | `TrainInputBound`, 54 s |
| Hang | 0, - (rank 1 does not answer), 0 | 0 | - | `TrainNoProgress`, 63 s |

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
spent 0.768 of each step waiting, and all three ranks ran at the same 3.4
steps per second.

Find the rank with the lowest communicate share. It is usually the rank the
others wait for. Then check its compute seconds per step. If that rank is
the outlier, the fault is on that rank. If every rank computes at the same
speed and communicate is high on all of them, the time goes into the
transfer between ranks, or into a rank that has stopped.

The same holds for a watchdog timeout. The [Flight Recorder write-up][fr]
says the rank that first raises a timeout is rarely the one that caused it.
Start from the rank that is not in the collective.

### A slow node

Kubernetes can change a running container's CPU limit in place. The resize
goes through the Pod's `resize` subresource, and the restart count does not
move. In-place resize was alpha in v1.27, beta in v1.33 and went GA in v1.35
([Kubernetes blog][resize-blog]). The [resize task page][resize-task] asks
for a server at 1.33 or later and kubectl at least v1.32 for
`--subresource=resize`.

Step 10 takes rank 1 from a CPU limit of 1 to 250m, and its request from
500m to 125m, with the kubelet changing the container's `cpu.max`. In a test
on kind during the lab's development the quota changed in about a second
with `restartCount` at 0, and the lab's own output shows the limit at 250m
and the restart count at 0. How a CPU limit becomes a quota is explained in
[19.02][c1902].

The result is the second row of the table. Rank 1 spends 0.254 s computing
each step, against 0.064 s on ranks 0 and 2, and 0.855 of its step is
compute. The other two spend 0.768 of theirs in communicate, waiting for
it. `TrainStraggler` fired 49 s after the change and named rank 1 only
(`TrainGoodputLow` fired as well, with goodput at 0.357).

The steps per second do not name the slow rank. All three ranks run at 3.4
steps per second, because they all move at rank 1's pace. The per-rank split
can. When the limit goes back to 1 CPU, the alerts clear.

### A slow network

Now the opposite case. The lab adds a 25 ms delay on rank 2's link. A Pod's
`eth0` is one end of a veth pair. The other end sits in the network namespace
of the kind node, which is a container of its own, so the lab runs `tc` on
the node with `docker exec`. It reads the peer's index from inside rank 2
(`/sys/class/net/eth0/iflink`), matches it in `ip -o link` on the node to
get the host-side name, and adds a `netem` qdisc to that device.
[`tc-netem`][netem] describes it as network emulation for testing protocols.
The kind node image installs iproute2, so `tc` is already there
([kind's base Dockerfile][kind-dockerfile]), and no Pod gets `NET_ADMIN`:
step 11 prints `capabilities added:` with nothing after it.

A qdisc on the host-side device shapes the packets that leave the node
towards that Pod, so traffic into rank 2 takes 25 ms longer. Every rank's
all-reduce includes a transfer with rank 2, and the collective is
synchronous, so all three ranks wait. That is a reading of how the qdisc and
the collective fit together, and the lab's numbers are consistent with it:
the third row of the table shows compute equal on every rank (0.073 to
0.074) and about 0.70 of every rank's step in communicate. This is the mirror
image of the slow node. No rank is behind on compute, so there is no
straggler to name, and the lab checks that `TrainStraggler` stays quiet.
`TrainCommunicationBound` fired 55 s after the fault.

Read this one with care. The delay sits on a kernel network device, and it
applies to the TCP traffic that gloo uses. A fabric that bypasses the
kernel network stack, as RDMA does, would not pass through that qdisc. Treat
the 25 ms as a picture of the signature, not as a measurement of a GPU
network. The lab removes the delay before the next fault.

### A starved loader

This fault leaves compute alone and slows the input. The lab writes a
control file on the checkpoint volume, and each rank adds 0.2 s to its data
phase for every step. The data share rises from about 0.05 to about two
thirds on every rank (0.665 to 0.669), and compute stays near 0.08 s per
step on all three. The whole job waits on the loader.
`TrainInputBound` fired 54 s after the fault, and the stand-in MFU fell from
0.53 to 0.185.

A slow rank looks different: one rank's compute grows, and the others'
communicate share grows. A slow network looks different too: compute is
unchanged and communicate grows. A starved loader is the one fault where the
data phase itself takes over.

`GPUAllocatedIdle` also fires in the alert list of step 12. It comes from
the idle GPU that the lab set up in step 9, not from the loader. A second
alert in the list is often a separate problem, so read an alert list as one
alert per cause. The fix for a starved loader is the data path, in 12.25
<!-- link-later: 12.25 -->.

### A hang

A hang is the case where the step counter stops. The lab sends SIGSTOP to
rank 1's worker through `kubectl exec`. A process that is PID 1 in its
container ignores signals that it receives from inside its own PID
namespace, because the kernel protects init. SIGSTOP sent that way does
nothing, and in the lab's first attempt it did nothing: with Python as PID 1,
`kill -STOP` left the process sleeping. So the lab keeps a shell as PID 1
and runs the Python worker as the shell's child. The worker writes its own
PID to `/tmp/worker.pid`, and step 15 stops that PID and prints
`State:  T (stopped)`.

What the metrics show, in the order they arrive:

- `TrainNoProgress` and `TrainRankScrapeFailing` fire 63 s after the stop.
  The step rate of ranks 0 and 2 is 0 and goodput is 0. Rank 1 has no rate
  line at all, which matches its failed scrape.
- `TrainCheckpointStale` fires at 77 s. The newest checkpoint was 92 s old
  when the lab read it, against the threshold of 3 intervals (60 s).
- `TrainRankMissing` is in the list as well, because rank 1's series went
  stale and only two ranks report.

Then the gloo timeout, set to 150 s in the lab, ends the job. Rank 0 was
waiting to receive and rank 2 was waiting to send. Both logged a `Timed out waiting
150000ms` error at the same step (2620), the first for a `recv` operation and
the second for a `send` operation, and both exited with code 1. Rank 1 still
reads `Running`, because it is stopped and never reaches its own timeout.
`kubectl get pods` shows two `Failed` Pods and one healthy-looking one. The
lines the lab kept do not name the stopped rank. The one alert left after the
job ended was `TrainRankScrapeFailing`, and that is the alert that points at
the rank to act on.

The default for the gloo timeout is 30 minutes, per the
[distributed docs][pt-dist]. Without the lab's 150 s, the other ranks could
have waited up to that long, and the alerts above are the only thing that
would have said so.

## The GPU forms of the same faults

The lab runs gloo on CPU, so it has no GPU watchdog and no GPU trace. On a
GPU job the collectives run through NCCL, and PyTorch has three tools for the
hang case. Everything in this section is cited from upstream pages and was
not run: it needs NCCL and GPUs.

### The NCCL watchdog

The timeout that ends a hung NCCL job is raised by PyTorch's watchdog thread,
not by the NCCL library. The default is 10 minutes for NCCL and 30 minutes
for the other backends ([distributed docs][pt-dist]). On a GPU job, a hung
collective can hold devices for that long before anything ends.

Meta's [Flight Recorder write-up][fr] found that almost all watchdog
timeouts are collective desync, not slowness or a hung kernel. The ranks
call collectives in a different order, or do not call one at all, so they
wait on each other. A longer timeout does not fix a desync. The write-up
names CPU-side stalls, such as data loading, checkpointing and compilation
on one rank, as a common cause: the stalled rank never schedules the
collective, and the other ranks time out. That is why a starved loader and a
hang can end in the same watchdog alert. Find the rank that is not in the
collective, and do not start with the ranks that timed out.

### TORCH_NCCL_ASYNC_ERROR_HANDLING

This variable sets what PyTorch does after the watchdog finds an async NCCL
error. The documented values are:

- `0`: no handling of asynchronous NCCL errors.
- `1`: abort the NCCL communicator and tear down the process.
- `2`: only abort the NCCL communicator.
- `3`: tear down the process without aborting the communicator.

The default is 3 ([environment variables][pt-env]). Check the value your
PyTorch version uses, and write it into the job's manifest so a reader does
not have to guess.

### Flight Recorder

The Flight Recorder is a per-rank ring buffer on the CPU side, shared by all
process groups. For each collective it keeps the type, the state (not
scheduled, scheduled, started or completed), the input and output dtype and
size, and the call stack. A dump is triggered at a timeout, and a side
channel on a `TCPStore` tells the other ranks to dump too ([PyTorch
blog][fr]).

`TORCH_NCCL_TRACE_BUFFER_SIZE` sets how many events the buffer keeps, and 0
turns the recorder off. `TORCH_NCCL_DUMP_ON_TIMEOUT` asks for the dump, and
it needs a buffer size above 0 ([environment variables][pt-env]).

The two PyTorch pages disagree on the variable that names the dump file. The
2.15 environment-variable page names `TORCH_NCCL_DEBUG_INFO_TEMP_FILE`. The
Flight Recorder tutorial names `TORCH_FR_DUMP_TEMP_FILE`, with the default
prefix `/tmp/nccl_trace_rank_` and one file per rank. The tutorial also gives
a default buffer of 2000 entries and the analyser `torchfrtrace DIR` (or
`python fr_trace.py DIR`) ([tutorial][fr-tutorial]). Check which name your
PyTorch version reads. A path under a container's `/tmp` does not survive a
restart, so point the dump at a volume.

The blog lists Gloo among the backends Flight Recorder is planned to cover,
so gloo has no recorder today. The lab's per-phase timer is the stand-in: it
cannot show a call stack, but it does show which phase a rank is in.

### Straggler detection as a product

CoreWeave ships GPU straggler detection as a SUNK feature of Mission Control
that flags the rank that falls out of sync ([CoreWeave docs][cw-enable]). The
pages are partly behind a login, so the chapter states no thresholds. The
lab's `TrainStraggler` named rank 1 in the slow-node case, the rank with the
highest compute time. A product does the same job across more ranks, with
history and a dashboard. The habit is the same either way: name the rank
first, then the phase, then the resource.

## GPU efficiency: busy is not useful

A GPU can read busy and still spend its time on work that does not move
training forward. The reverse happens too: a GPU that reads low may be the
one waiting on everything else. This section covers the GPU field the lab
reads, what it can and cannot tell you, the fields that say more, and how to
tell a starved data loader from a GPU that is idle.

### What DCGM_FI_DEV_GPU_UTIL_RATIO says

NVML defines the utilisation it reports as a share of time, not a share of
work. The field `nvmlUtilization_t.gpu` is documented as "Percent of time
over the past sample period during which one or more kernels was executing
on the GPU." ([NVML utilization structure][nvml]). The `memory` field is the
same kind of measure for memory: the percent of time global memory was being
read or written.

Two things follow from that sentence. The first is that the number counts
time, not work. The second is an inference from the definition, not a claim
the NVML page makes: a kernel that occupies one SM for the whole sample
period would read 100 percent, the same as a kernel that keeps every SM full,
and a kernel that spins while it waits for a peer in a collective is still a
kernel that is running. A GPU can therefore read near 100 percent while most
of it does little useful work. The lab does not measure this.

DCGM exported this field as `DCGM_FI_DEV_GPU_UTIL`, in percent. dcgm-exporter
4.9.0 renamed it to `DCGM_FI_DEV_GPU_UTIL_RATIO`, a value from 0 to 1.
Chapters [12.02][c1202] and [12.12][c1212] both record the rename. A panel
or rule written for the percent scale reads values a hundred times too small
once the name changes. Every reading in this chapter comes from the
`_RATIO` name, and the stub exporter from [12.12][c1212] returns whatever
value it was given.

The lab cannot show a GPU that reads 90 percent and does little. The stub's
0.92 in step 13 is a value the stub was given, not a measurement, so it says
nothing about what that GPU was doing. Use the lab to see the alert and its
wiring. Do not use it to judge utilisation.

### The profiling fields

Utilisation says that some kernel ran. The profiling fields say how much of
the hardware that kernel used. DCGM reads them from the GPU's hardware
counters. These are the current names and IDs, from the
[DCGM field ID reference][dcgm-fields], with the older name of each:

- `DCGM_FI_PROF_GR_ENGINE_UTIL_RATIO` (1001), the ratio of time the graphics
  engine is active. Older name: `DCGM_FI_PROF_GR_ENGINE_ACTIVE`.
- `DCGM_FI_PROF_SM_UTIL_RATIO` (1002), the ratio of cycles an SM has at
  least one warp assigned. Older name: `DCGM_FI_PROF_SM_ACTIVE`.
- `DCGM_FI_PROF_SM_OCCUPANCY_RATIO` (1003), the ratio of warps resident on
  an SM. Older name: `DCGM_FI_PROF_SM_OCCUPANCY`.
- `DCGM_FI_PROF_TENSOR_UTIL_RATIO` (1004), the ratio of cycles a tensor pipe
  is active. Older name: `DCGM_FI_PROF_PIPE_TENSOR_ACTIVE`.
- `DCGM_FI_PROF_DRAM_UTIL_RATIO` (1005), the ratio of cycles the device
  memory interface is active sending or receiving data. Older name:
  `DCGM_FI_PROF_DRAM_ACTIVE`.

dcgm-exporter's [default counters file][dcgm-default] enables the
utilisation, graphics-engine, tensor and DRAM fields, and comments out the SM
utilisation and SM occupancy fields. A stock install therefore does not
return the two SM series. To collect them, enable those lines in the
counters file you mount.

Profiling has two limits to plan around. DCGM provides the metrics at 1 Hz by
default, and the collection "will conflict with usage of other developer
tools from NVIDIA", such as Nsight Systems and Nsight Compute
([feature overview][dcgm-overview]). A profiling session on a GPU that the
exporter is profiling needs the exporter's profiling paused first, so treat
the two as separate tools. None of this was run: the stub has no profiling
series. See Cited, not run.

### MFU in practice

[12.22][c1222-mfu] defines MFU and the wall-clock terms once. This section
covers how the lab uses it. The lab runs CPU ranks (torch 2.15.0+cpu), so
there is no GPU peak to divide by. Each rank measures its own peak with a
matrix multiply when it starts (113.2 GFLOP/s for rank 0 in the lab run),
and the recording rule `job:train_mfu:ratio` divides by that. The result is
a stand-in. It shows the pattern, not a real hardware efficiency.

The useful reading is the change. The stand-in MFU was 0.53 on the healthy
job, 0.193 under the slow node and 0.185 under the starved loader. The two
faults cut it by about the same amount and look different in the phase
split, which is why MFU alone does not name a cause.

A real MFU needs three things the lab does not have: the model FLOPs per
token or sample (6 times the parameters, as 12.22 counts), the measured
tokens or samples per second, and the datasheet peak of the device. 12.22
uses 989.5 TFLOPs for a dense BF16 H100. The lab's rule has the same shape
with a measured CPU peak in place of the datasheet number.

### A starved loader looks like an idle GPU

When the loader falls behind, the GPU waits for the next batch. No kernel
runs during that wait, so the utilisation field drops as well (an inference
from the definition above). A rule on utilisation alone cannot tell a starved
loader from an idle GPU.

Three signals separate them. The data phase takes a growing share of each
step. The compute time per step does not change. MFU falls. Step 12 shows all
three: the data share was 0.665 to 0.669 on every rank, compute stayed near
0.08 s, and the stand-in MFU was 0.185. The loader alerts clear when the
delay is removed. The fix for a starved loader is the data path, in 12.25
<!-- link-later: 12.25 -->.

A low data share with a low MFU is a different problem. If the data share is
small and compute per step is unchanged, look at the checkpoint writes and,
on a compiled model, at compilation: the [Flight Recorder write-up][fr] names
both as CPU-side stalls.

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
from kube-state-metrics. `kube_pod_container_resource_requests` is marked
STABLE in the kube-state-metrics docs, with the labels `namespace`, `pod`,
`uid`, `container`, `node`, `resource` and `unit`, and the page suggests
`kube_pod_resource_request` from kube-scheduler as the more precise source
([pod metrics][ksm-pod]). The resource name is `nvidia_com_gpu`.

The `and on (namespace, pod)` clause keeps only the idle GPUs whose holding
Pod asks for one. A GPU that no Pod asks for does not match, so the rule
stays quiet about it. That is the point of the join. The lab holds the rule
for 1 minute. A production rule would hold it for 30 minutes to hours, so a
job between two phases does not page anyone.

The stub's series carry a `gpu` label and no Pod labels, and the join needs
`namespace` and `pod`. The scrape config of the stub job has a
`metric_relabel_configs` rule that maps gpu 0 to the Pod `gpu-busy` and gpu 1
to the Pod `idle-notebook`. A real dcgm-exporter adds `namespace`, `pod` and
`container` labels itself, with its Kubernetes mapping. That mapping was not
run here. [12.08][c1208] does the same relabelling for the stub.

The node advertises two GPUs it does not have, by a status patch as
[12.12][c1212] does in its step 7, so two Pods can request one each. Step 9
starts both Pods and edits the stub's ConfigMap so that the GPU of
`idle-notebook` reports 0.01 from then on. The stub reads its values from a
ConfigMap mounted into its Pod. The kubelet refreshes a mounted ConfigMap
within about a minute, and the rule averages over two minutes and then waits
its 1 minute, so the alert lags the change by several minutes.

### What the rule drives

The alert does not reclaim anything. It starts a decision. Three things can
act on it: the culler in [12.05][c1205] for a notebook, a Kueue quota or
preemption in [12.16][c1216], or a ticket for a person to read. The rule's
`runbook` annotation says the same in one line.

Step 13 shows the alert firing 284 s after the stub was edited, which fits
the ConfigMap refresh, the two-minute average and the minute of `for`. It
fires for `idle-notebook` on gpu 1 and for no other Pod. The busy GPU, at
the stub's 0.92, is far above the 0.05 threshold and does not fire. The rule
joins on the holding Pod, so the alert names `p12-24-train/idle-notebook` and
not a GPU index alone.

### An idle GPU nobody holds

The reclaim step is done by hand in the lab: delete the Pod that holds the
idle GPU. A culler or a quota would do the same job in production. The alert
cleared 6 s after the delete, while the stub kept reporting 0.01 on gpu 1.

The relabel rule is a fixed mapping from the GPU index to a Pod name, so the
series still says `idle-notebook` after the Pod is gone (an inference from
the wiring). The GPU is still idle, and it is now unheld. That is capacity,
not a waste to chase: a new Pod that asks for a GPU can take it, and the rule
should not page anyone for it. The only thing that changed between a firing
alert and a clear one is that no Pod asks for the GPU, so the join is what
ended the alert. Without it, the alert would keep firing for a GPU that no
one holds and would name nobody to act on. [12.12][c1212]'s rules cover a
GPU that went missing, and this rule does not.

## When the error is a memory error

A GPU job that fails with "out of memory" in its logs or its Pod status can
fail for three different reasons, and the fix for one can make another worse.
[12.17][c1217-oom] separates them, runs the first and cites the other two.
This chapter does not repeat that. Start there.

| What you see | Where it is covered in 12.17 |
|---|---|
| `OOMKilled` on the container | [OOMKilled: the host memory limit][c1217-host] |
| A CUDA out-of-memory error in the logs | [CUDA out of memory: the process, mid-run][c1217-cuda] |
| An engine that cannot allocate its KV cache at start | [The KV cache that cannot be allocated][c1217-kv] |

Lowering `--gpu-memory-utilization` is not a blanket fix, and 12.17 shows the
case where it backfires. To tell `OOMKilled` apart from `Evicted`, which both
show up on a Pod, read [19.01][c1901].

## Hands-on: three ranks, four faults and an idle GPU

The lab runs the alert rules and the metrics from the earlier sections
against a job of three training ranks. Steps 1 to 3 need no cluster. Steps 4
to 9 build a cluster, start a healthy job and two Pods that ask for a GPU.
Steps 10 to 15 then inject a slow node, a slow network, a starved loader, an
idle GPU and a hang, and read each one from the metrics. Every fault is
injected on purpose, and the script removes the first three again. Steps 3
and 15 are marked deliberate because they end in a failure: a failed test
and a job that exits.

The namespaces, the NetworkPolicies, the Prometheus and kube-state-metrics
manifests and the rank Pods are long, so the chapter does not repeat them.
They are in [`labs/12-24.sh`](../examples/security-lab/labs/12-24.sh), which
holds every manifest in full, with the baseline on every Pod. Where a step
needs a manifest to be understood, the chapter shows a fragment with no
`kind:` line. The captured output of every step is the lab's recorded run.
Several commands call three helpers from the script, `pq` (one PromQL
query), `byrank` (the result of a per-rank query, one line per rank) and
`firing` (the alerts firing now), so run the steps in order.

### Lab header

- **Tier:** A (kind). No GPU. The DCGM exporter is the stub from
  [12.12](12-gpu-fleet-operations.md).
- **Versions:** kind v0.33.0; the node image `kindest/node:v1.37.0`, pinned
  by digest; kubectl v1.37.2; promtool 3.16.0; torch 2.15.0+cpu; numpy
  2.5.5; Prometheus v3.16.0 and kube-state-metrics v2.21.0, both pinned by
  digest; `python:3.12-slim` at the digest that 12.12 pins
  (`sha256:5b5fe805...`). The registry's index digest for that tag has moved
  on since: it is `sha256:d3483490...` on 2026-12-22. The old pin still
  resolves, and the lab keeps it so the image stays the one 12.12 built. The
  digests of Prometheus, kube-state-metrics and the kind node image were
  re-read the same day and had not changed.
- **Checks:** each download is checked against its SHA-256. The promtool
  pin comes from the release's published `sha256sums.txt`, and the script
  stops on a mismatch. kind and kubectl are checked the same way.
- **Recorded run:** a GitHub-hosted runner with Ubuntu 26.04, kernel
  7.0.0-1024-azure, 4 vCPU and 16 GiB. The
  [run is here][run]. It was the third run of the script on a runner. Runs 1
  and 2 also passed every check, and run 3 is the recording that this
  chapter's output blocks and numbers come from.
- **Harness header:** the transcript's first lines read "a kind cluster of 0
  nodes", with the Kubernetes version and node runtime left blank. They do not
  describe the cluster. The script makes its own cluster (the harness runs it
  as `cluster=none`), and step 4 shows it with one node at v1.37.0.
- **Time:** the job took 13 minutes. The cluster was ready in 44 seconds,
  and the image was built and loaded in 70 seconds.
- **Memory (step 14, every pod running):** 1.7 GiB steady by
  `docker stats`, 990 MiB for the pods, and a peak of 4.2 GiB, mostly page
  cache.
- **Guards:** the script refuses a remote Docker engine and any kube context
  that does not start with `kind-`. etcd runs with fsync off
  (`unsafe-no-fsync`). That setting is for this lab only. On a node that
  holds data it makes etcd unsafe.
- **If something fails:** see
  [What did not work the first time](#what-did-not-work-the-first-time).

### Part A: the rules, proven without a cluster

Part A needs no cluster. promtool checks the alert rules and runs their unit
tests on input series that the test file writes out, so the rules are proven
before any Pod exists.

#### Step 1: the tools

Each tool is downloaded at a pinned release. The script checks the SHA-256
of each download and prints one line per tool:

<!-- gate: output -->
```
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
promtool 3.16.0: sha256 68727009472a2c02... matches the pin and the published file
```

Then it prints the versions it installed:

```bash
kind version; kubectl version --client | head -1; promtool --version | head -1 | cut -d' ' -f1-3
```

<!-- gate: output -->
```
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
promtool, version 3.16.0
```

#### Step 2: promtool checks and tests

Two commands do the work. `promtool check rules` reads the rule files and
checks their syntax and names. `promtool test rules` runs the unit tests.
Each test writes input series, evaluates the rules at a set time and
compares the alerts it gets with the alerts it expects. The
[promtool unit testing page][promtool-unit]
documents the format.

```bash
promtool check rules training-alerts.rules.yml gpu-efficiency.rules.yml
```

<!-- gate: output -->
```
Checking training-alerts.rules.yml
  SUCCESS: 13 rules found

Checking gpu-efficiency.rules.yml
  SUCCESS: 1 rules found
```

```bash
promtool test rules training-alerts.test.yaml gpu-efficiency.test.yaml
```

<!-- gate: output -->
```
Processing test file: training-alerts.test.yaml
  SUCCESS

Processing test file: gpu-efficiency.test.yaml
  SUCCESS
```

The tests cover a straggler, the network, the input, a hang, a missing rank,
a stale checkpoint, goodput, MFU and an idle GPU. The lab counts the tests
with grep:

```bash
grep -c '^  - name:' training-alerts.test.yaml gpu-efficiency.test.yaml
```

<!-- gate: output -->
```
training-alerts.test.yaml:8
gpu-efficiency.test.yaml:1

check: the unit tests pass: ok
```

The input-series syntax and the `stale` marker are explained under
[Rules, each with a unit test](#rules-each-with-a-unit-test).

#### Step 3 (deliberate): a wrong test

This step fails on purpose. The script copies the test file with every
`eval_time: 2m` changed to `eval_time: 70s`:

```bash
sed 's/eval_time: 2m$/eval_time: 70s/' training-alerts.test.yaml > wrong.test.yaml
```

The cases now expect their alerts 10 s after the fault began, when the rules
have not yet held for their 30 s, so promtool must report a failure. A test
that cannot fail proves nothing, so this step checks that the tests can
fail. Run the next command with bash, because `PIPESTATUS` is a bash
variable.

```bash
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
    name: every rank in the all-reduce, all computing alike, fires TrainCommunicationBound and not TrainStraggler,
    alertname: TrainCommunicationBound, time: 1m10s, 
        exp:[
            0:
exit=1
```

The exit code is the result: 1. promtool lists the alert it expected at
`time: 1m10s`, and the `got` list is empty, because the straggler alert is
still pending. The output is cut to 14 lines by `head`, which is why it
stops partway through the second test.

### Part B: a cluster of its own

Part B shows fragments of the manifests in `labs/12-24.sh`, with no `kind:`
line, and the output of the run.

#### Step 4: kind create

The script creates one kind cluster named `p12-24-obs`, so its context is
`kind-p12-24-obs`. The cluster has one node and runs Pod Security at
`restricted` by default, through the same admission configuration as the
rest of the guide. It also sets etcd to skip fsync, which is the lab setting
from the header. The script prints the context and the time the cluster
took:

<!-- gate: output -->
```
kubectl context: kind-p12-24-obs
the cluster was ready after 44 seconds
```

```bash
kubectl get nodes
```

<!-- gate: output -->
```
NAME                       STATUS   ROLES           AGE   VERSION
p12-24-obs-control-plane   Ready    control-plane   22s   v1.37.0
```

The node is a Docker container. Its Pods' network interfaces sit in the
node's network namespace, and a later step runs `tc` there. The check below
confirms that the node image has `tc`:

```bash
docker exec "$NODE" sh -c 'command -v tc; tc -V'
```

<!-- gate: output -->
```
/usr/sbin/tc
tc utility, iproute2-6.15.0, libbpf 1.5.0
```

`tc` comes from iproute2. kind's base image installs it, as the
[kind base Dockerfile][kind-dockerfile]
shows.

#### Step 5: namespaces and default-deny

There are two namespaces. `p12-24-train` holds the ranks, and `p12-24-obs`
holds Prometheus, kube-state-metrics and the stub exporter. Both carry the
`restricted` Pod Security label. This is the namespace fragment:

```yaml
metadata:
  name: p12-24-train
  labels:
    pod-security.kubernetes.io/enforce: restricted
```

Each namespace also gets a default-deny NetworkPolicy. With an empty pod
selector and both policy types listed but no rules, it allows no ingress
and no egress until another policy names the traffic:

```yaml
metadata:
  name: default-deny
  namespace: p12-24-train
spec:
  podSelector: {}
  policyTypes:
    - Ingress
    - Egress
```

The allows that the scrapes need come next. The training namespace gets
`allow-training-group`. The monitoring namespace gets `prometheus` and
`kube-state-metrics`. Step 7 adds one more for the stub exporter. The
[NetworkPolicy][netpol] reference explains how the rules combine. This is
the part of `allow-training-group` that answers the first threat of the
chapter, a metrics port that any Pod can read:

```yaml
metadata:
  name: allow-training-group
  namespace: p12-24-train
spec:
  podSelector:
    matchLabels:
      ml.bookstore/training-group: p12-24
  policyTypes: [Ingress, Egress]
  ingress:
    - from:                    # the ranks talk to each other
        - podSelector:
            matchLabels:
              ml.bookstore/training-group: p12-24
    - from:                    # Prometheus reads the metrics port
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p12-24-obs
          podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - {protocol: TCP, port: 9100}
```

The ranks also have an egress rule to their own group and to cluster DNS,
and nothing else. A Pod in another namespace, or a Pod of the same namespace
outside the training group, has no allow to the ranks' ports. The step
applies the policies and lists the namespaces with their Pod Security label:

```bash
kubectl apply -f netpol.yaml | sed 's/ created//'
kubectl get ns "$NS" "$OBS" -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```
networkpolicy.networking.k8s.io/default-deny
networkpolicy.networking.k8s.io/allow-training-group
service/train
persistentvolumeclaim/p12-24-ckpt
networkpolicy.networking.k8s.io/default-deny
networkpolicy.networking.k8s.io/prometheus
networkpolicy.networking.k8s.io/kube-state-metrics
NAME           STATUS   AGE   ENFORCE
p12-24-train   Active   0s    restricted
p12-24-obs     Active   0s    restricted
```

The `sed` drops the word "created" from each line. Both namespaces are
`Active` with `ENFORCE` set to `restricted`.

#### Step 6: the image

The training image is built in the lab, not pulled. It starts from
`python:3.12-slim` at the digest that
[12.12](12-gpu-fleet-operations.md) pins. The wheels are hash-pinned. The
torch wheel is the CPU build, 2.15.0+cpu, and numpy 2.5.5 comes from the
file that [12.21](21-training-that-survives-failure.md) uses.

```bash
docker build --progress=plain -t "$IMG" img 2>&1 | grep -E 'torch 2\.|ERROR' | sed 's/^#[0-9]* [0-9.]* //'
docker image inspect "$IMG" --format '{{.Size}} bytes'
kind load docker-image "$IMG" --name "$CLUSTER" >/dev/null 2>&1; echo "kind load exit=$?"
```

<!-- gate: output -->
```
torch 2.15.0+cpu numpy 2.5.5 gloo True
323394733 bytes
kind load exit=0
```

The build line shows the torch and numpy versions. `gloo True` reports that
the gloo backend is available to torch. The image is 323 MB, and the build
and load took 70 seconds.
`kind load` puts the image on the node, so the cluster needs no registry.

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
serviceaccount/dcgm-exporter-stub
configmap/dcgm-exporter-stub
daemonset.apps/dcgm-exporter-stub
service/dcgm-exporter
networkpolicy.networking.k8s.io/dcgm-exporter-stub
Waiting for deployment "prometheus-server" rollout to finish: 0 of 1 updated replicas are available...
deployment "prometheus-server" successfully rolled out
Waiting for deployment "kube-state-metrics" rollout to finish: 0 of 1 updated replicas are available...
deployment "kube-state-metrics" successfully rolled out
Waiting for daemon set "dcgm-exporter-stub" rollout to finish: 0 of 1 updated pods are available...
daemon set "dcgm-exporter-stub" successfully rolled out
```

The `wc -l` at the third command prints 8: one line for each object applied
from the monitoring manifest. The stub's apply prints five lines, the last
of which is its own NetworkPolicy.

#### Step 8: three ranks, one Prometheus

Each rank is a Pod in `p12-24-train` with the `app=train` label. Its
security fields follow the baseline from
[01.01](../01-core-workloads/01-pods.md#baseline), and the full manifest is
in `labs/12-24.sh`.

Every rank serves its metrics on port 9100, and Prometheus scrapes that
port. The lab starts the three ranks and waits for them to be Ready:

```bash
kubectl apply -f ranks.yaml | sed 's/ created//'
kubectl -n "$NS" wait --for=condition=Ready pod -l app=train --timeout=240s
```

<!-- gate: output -->
```
pod/rank-0
pod/rank-1
pod/rank-2
pod/rank-0 condition met
pod/rank-1 condition met
pod/rank-2 condition met
```

The script then waits so that every 30-second window holds healthy data and
the step-time reference exists:

<!-- gate: output -->
```
waiting 75 s so every 30 s window holds healthy data and the step-time reference exists
```

The next commands check the exposition text. The lab keeps it in
`scrape.txt`. It counts the `train_` series, shows the ones the rules use,
and runs `promtool check metrics` on the text.

```bash
grep -c '^train_' scrape.txt
grep -E '^train_(steps_total|samples_total|phase_seconds_total|world_size|checkpoint_interval_seconds|step_seconds_(count|bucket\{rank="1",le="(0.1|0.15|\+Inf)"\}))' scrape.txt
promtool check metrics < scrape.txt 2>&1; echo "promtool check metrics: exit=$?"
pq 'count(up{job="train"} == 1)' '"ranks scraped: " + .data.result[0].value[1]'
```

<!-- gate: output -->
```
27
train_step_seconds_bucket{rank="1",le="0.1"} 81
train_step_seconds_bucket{rank="1",le="0.15"} 1144
train_step_seconds_bucket{rank="1",le="+Inf"} 1151
train_step_seconds_count{rank="1"} 1151
train_steps_total{rank="1"} 1151
train_samples_total{rank="1"} 589312
train_phase_seconds_total{rank="1",phase="data"} 5.523402
train_phase_seconds_total{rank="1",phase="compute"} 92.745724
train_phase_seconds_total{rank="1",phase="communicate"} 24.879536
train_world_size{rank="1"} 3
train_checkpoint_interval_seconds{rank="1"} 20.0
promtool check metrics: exit=0
ranks scraped: 3
rule group gpu-efficiency: 1 rules
rule group train-alerts: 8 rules
rule group train-signals: 5 rules
```

The last three lines come from the Prometheus rules API, which the lab
queries separately. They show the three rule groups that loaded: one with
1 rule, one with 8 and one with 5.

Prometheus sees one `up` series per rank. The lab lists the Pods, then the
`up` values, then the first two log lines of rank 0:

```bash
kubectl -n "$NS" get pods -o wide | awk '{print $1, $2, $3, $5}' | column -t
pq 'up{job="train"}' '.data.result | sort_by(.metric.pod)[] | "up{pod=\(.metric.pod), instance=\(.metric.instance)} \(.value[1])"' | sed -E 's/instance=[0-9.]+:/instance=<pod ip>:/'
kubectl -n "$NS" logs rank-0 | head -n 2
```

<!-- gate: output -->
```
NAME    READY  STATUS   AGE
rank-0  1/1    Running  2m17s
rank-1  1/1    Running  2m17s
rank-2  1/1    Running  2m17s
up{pod=rank-0, instance=<pod ip>:9100} 1
up{pod=rank-1, instance=<pod ip>:9100} 1
up{pod=rank-2, instance=<pod ip>:9100} 1
t=1797950540.624 rank=0 start world=3 params=2099712 peak_gflops=113.2
t=1797950546.117 rank=0 step=50 loss=1.0194 step_s=0.102
```

The `sed` at the end replaces each Pod address with `<pod ip>`. Every `up`
value is 1, so all three ranks are being scraped.

The last check is the baseline of a healthy job. Each query runs against
the same 30-second window:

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
rank 0: 9.24
rank 1: 9.2
rank 2: 9.28
median step time, seconds:
0.124
share of the step in each phase:
rank 0 data: 0.047
rank 0 compute: 0.768
rank 0 communicate: 0.185
rank 1 data: 0.045
rank 1 compute: 0.74
rank 1 communicate: 0.215
rank 2 data: 0.047
rank 2 compute: 0.76
rank 2 communicate: 0.193
compute seconds per step:
rank 0: 0.083
rank 1: 0.08
rank 2: 0.082
training goodput (against the healthy step time) and the stand-in MFU:
0.973
0.53
age of the newest checkpoint, seconds:
3
alerts firing: none
```

<!-- gate: output -->
```
check: the three ranks are scraped: ok
```

The three ranks run at about 9.2 steps per second each, with a median step
time of 0.124 s. Compute takes about three quarters of each step. Goodput is
0.973 against the healthy step time. The MFU is 0.53, and it is a stand-in,
because this lab has no GPU to measure. The definitions of goodput and MFU
are in [12.21](21-training-that-survives-failure.md) and
[12.22](22-collectives-parallelism-and-the-gpu-fabric.md). No alert is
firing, which is the expected state of a healthy job.

#### Step 9: two Pods ask for a GPU

In step 7 the script patched the node's status to advertise two GPUs that it
does not have, as [12.12](12-gpu-fleet-operations.md) does in its step 7. Two
Pods each ask for one. The fragment below shows the GPU part of one of them.
The full Pods, `gpu-busy` and `idle-notebook`, carry the baseline and are in
`labs/12-24.sh`:

```yaml
metadata:
  name: idle-notebook
  labels:
    app: gpu-holder
spec:
  containers:
    - name: app
      resources:
        limits:
          nvidia.com/gpu: 1
```

The lab lists both Pods by their GPU limit, then queries kube-state-metrics
for the GPU requests:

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

Both Pods request one `nvidia_com_gpu`. The Pods set only a limit, and
Kubernetes takes the request of an extended resource from its limit. The
kube-state-metrics series `kube_pod_container_resource_requests` is a stable
gauge, and its labels include the namespace, the Pod and the resource. The
[kube-state-metrics pod metrics page][ksm-pod] lists them. The same page
recommends `kube_pod_resource_request` from kube-scheduler as the more
precise source.

The script then edits the stub's ConfigMap so that the GPU of `idle-notebook`
reports 0.01 instead of the 0.35 that 12.12's stub ships with. From this point
the stub says that one of the two GPUs is idle. The kubelet refreshes the
mounted ConfigMap within about a minute, and the idle rule averages over two
minutes, so the alert is read in step 13.

#### Step 10: a slow node

Rank 1 loses three quarters of its CPU while the job runs. The patch resizes
the running container in place, so the Pod is not replaced and the other
ranks wait for it. The resize subresource needs kubectl v1.32 or later and a
server at 1.33 or later ([resize task][resize-task]). The script waits for the
alert and prints how long it took, counted from the moment the fault went in.

```bash
kubectl -n "$NS" patch pod rank-1 --subresource resize --patch '{"spec":{"containers":[{"name":"trainer","resources":{"requests":{"cpu":"125m"},"limits":{"cpu":"250m"}}}]}}' | sed 's/ patched//'
kubectl -n "$NS" get pod rank-1 -o jsonpath='cpu limit {.spec.containers[0].resources.limits.cpu}, restarts {.status.containerStatuses[0].restartCount}{"\n"}'
echo "compute seconds per step:"; byrank 'job_rank:train_compute_seconds_per_step:ratio'
echo "share of the step in each phase:"; byrank 'job_rank_phase:train_phase_share:ratio'
echo "steps per second:"; byrank 'sum by (rank) (rate(train_steps_total[30s]))'
echo "training goodput, MFU:"; pq 'job:train_goodput:ratio' '.data.result[0].value[1] | tonumber * 1000 | round / 1000'; pq 'job:train_mfu:ratio' '.data.result[0].value[1] | tonumber * 1000 | round / 1000'
echo "alerts firing: $(firing)"
```

<!-- gate: output -->

```text
pod/rank-1
cpu limit 250m, restarts 0

TrainStraggler fired 49 s after the fault
# ...
compute seconds per step:
rank 0: 0.064
rank 1: 0.254
rank 2: 0.064
share of the step in each phase:
rank 0 data: 0.016
rank 0 compute: 0.216
rank 0 communicate: 0.768
rank 1 data: 0.04
rank 1 compute: 0.855
rank 1 communicate: 0.105
rank 2 data: 0.017
rank 2 compute: 0.215
rank 2 communicate: 0.768
steps per second:
rank 0: 3.4
rank 1: 3.4
rank 2: 3.36
training goodput, MFU:
0.357
0.193
alerts firing: TrainGoodputLow, TrainStraggler(rank 1)

check: TrainStraggler names rank 1 only: ok
the CPU limit is back; alerts firing: none
```

`TrainStraggler` fired 49 s after the fault and named rank 1 alone. Rank 1
computed for 0.254 s per step, against 0.064 s on ranks 0 and 2, which spent
0.768 of each step in communicate, waiting for rank 1. The restart count
stayed at 0. Goodput fell to 0.357 and `TrainGoodputLow` fired with it. The
MFU of 0.193 is a stand-in in this lab, so read it as a direction only. The
script restores the limit to 1 CPU afterwards, and the alerts clear.

#### Step 11: a slow network

This step adds 25 ms of delay on the host-side end of rank 2's veth pair. The
lab runs `tc` inside the kind node container with `docker exec`, so the Pod
itself needs no extra capability. The [tc-netem manual][netem] describes the
qdisc. `docker exec` into a node is root on that machine, which is why this
is a lab tool and not a pattern for a shared node.

```bash
echo "rank 2's eth0 peers with index $(kubectl -n "$NS" exec rank-2 -- cat /sys/class/net/eth0/iflink); on the node that is $V"
docker exec "$NODE" tc qdisc add dev "$V" root netem delay 25ms
docker exec "$NODE" tc qdisc show dev "$V"
kubectl -n "$NS" get pod rank-2 -o jsonpath='capabilities added: {.spec.containers[0].securityContext.capabilities.add}{"\n"}'
echo "compute seconds per step:"; byrank 'job_rank:train_compute_seconds_per_step:ratio'
echo "share of the step in each phase:"; byrank 'job_rank_phase:train_phase_share:ratio'
echo "steps per second:"; byrank 'sum by (rank) (rate(train_steps_total[30s]))'
echo "alerts firing: $(firing)"
```

<!-- gate: output -->

```text
rank 2's eth0 peers with index 12; on the node that is veth1b4a8c0d
qdisc netem 8001: root refcnt 5 limit 1000 delay 25ms seed 16033812283020814720
capabilities added: 

TrainCommunicationBound fired 55 s after the fault
# ...
compute seconds per step:
rank 0: 0.073
rank 1: 0.074
rank 2: 0.073
share of the step in each phase:
rank 0 data: 0.015
rank 0 compute: 0.279
rank 0 communicate: 0.706
rank 1 data: 0.017
rank 1 compute: 0.283
rank 1 communicate: 0.7
rank 2 data: 0.02
rank 2 compute: 0.277
rank 2 communicate: 0.703
steps per second:
rank 0: 3.84
rank 1: 3.8
rank 2: 3.8
alerts firing: TrainCommunicationBound, TrainGoodputLow

check: TrainStraggler stays quiet while the network is slow: ok
the delay is removed; alerts firing: none
```

The output prints `capabilities added:` with nothing after it, so the Pod
has no `NET_ADMIN`. `TrainCommunicationBound` fired 55 s after the fault. The
delay reached all three ranks, not rank 2 alone: each spent 0.700 to 0.706 of
its step in communicate. Because the slowdown is even, `TrainStraggler` stayed
quiet, and the check line records that. The script then deletes the qdisc.

#### Step 12: a starved loader

The slow part is now the input pipeline. A control file on the checkpoint
volume adds 0.2 s to every rank's data phase. A file that any rank can write
and every rank reads is a lab device, and it is the last row of the threats
table. A real job has a real loader to starve.

```bash
kubectl -n "$NS" exec rank-0 -- sh -c 'echo "{\"data_delay_s\": 0.2}" > /ckpt/control.json; cat /ckpt/control.json'
echo "share of the step in each phase:"; byrank 'job_rank_phase:train_phase_share:ratio{phase="data"}'
echo "compute seconds per step:"; byrank 'job_rank:train_compute_seconds_per_step:ratio'
echo "stand-in MFU:"; pq 'job:train_mfu:ratio' '.data.result[0].value[1] | tonumber * 1000 | round / 1000'
echo "alerts firing: $(firing)"
```

<!-- gate: output -->

```text
{"data_delay_s": 0.2}

TrainInputBound fired 54 s after the fault
# ...
share of the step in each phase:
rank 0 data: 0.669
rank 1 data: 0.666
rank 2 data: 0.665
compute seconds per step:
rank 0: 0.082
rank 1: 0.082
rank 2: 0.08
stand-in MFU:
0.185
alerts firing: GPUAllocatedIdle, TrainGoodputLow, TrainInputBound

the delay is removed; alerts firing: GPUAllocatedIdle
```

`TrainInputBound` fired 54 s after the fault. The data share rose from 0.015
to 0.02 in step 11 to between 0.665 and 0.669 on every rank, while compute per
step stayed near 0.08 s. That is the pattern to look for: compute does not
move, and the data share takes over the step. The `GPUAllocatedIdle` alert in
this output is the one from step 9, and step 13 deals with it. The script
removes the control file afterwards.

#### Step 13: the allocated-but-idle GPU

The two Pods of step 9 hold one GPU each, and the stub reports 0.92 on the
GPU held by `gpu-busy` and 0.01 on the GPU held by `idle-notebook`. The
script waits for `GPUAllocatedIdle` to fire and prints how long it took,
counted from the edit of the stub's ConfigMap in step 9. Then it reads the
utilisation per GPU and the alert:

```bash
pq 'DCGM_FI_DEV_GPU_UTIL_RATIO' '.data.result | sort_by(.metric.gpu)[] | "gpu \(.metric.gpu) held by \(.metric.namespace)/\(.metric.pod): \(.value[1])"'
pq 'ALERTS{alertname="GPUAllocatedIdle"}' '.data.result[] | "\(.metric.alertname) \(.metric.alertstate) gpu=\(.metric.gpu) pod=\(.metric.namespace)/\(.metric.pod)"'
```

<!-- gate: output -->

```text
GPUAllocatedIdle fired 284 s after the fault
# ...
gpu 0 held by p12-24-train/gpu-busy: 0.92
gpu 1 held by p12-24-train/idle-notebook: 0.01
GPUAllocatedIdle firing gpu=1 pod=p12-24-train/idle-notebook

check: GPUAllocatedIdle fires for idle-notebook only: ok
```

The alert fired 284 s after the edit, on the GPU that `idle-notebook` holds
and on no other, and the lab's check line says so. The reclaim is a delete of
the Pod that holds the idle GPU. The script does it by hand and prints a
note, because a culler or a quota would do it in a real cluster. Then it
measures how long the alert takes to clear and reads the GPU again:

```bash
kubectl -n "$NS" delete pod idle-notebook --wait=false
echo "GPUAllocatedIdle cleared $((SECONDS-T1)) s after the Pod was deleted; alerts firing: $(firing)"
pq 'DCGM_FI_DEV_GPU_UTIL_RATIO{gpu="1"}' '.data.result[] | "gpu \(.metric.gpu) still reports \(.value[1]), held by \(.metric.pod)"'
```

<!-- gate: output -->

```text
the reclaim action, by hand: delete the Pod that holds the idle GPU (a culler or a quota would do this); the stub still reports the GPU idle, but no Pod asks for it now
# ...
GPUAllocatedIdle cleared 6 s after the Pod was deleted; alerts firing: none
gpu 1 still reports 0.01, held by idle-notebook
```

The alert cleared 6 s after the delete. The stub still reports 0.01 for GPU
1, and its series still names `idle-notebook`, although no Pod asks for that
GPU now. The GPU is idle and unheld, which is capacity, not a page. The 0.01
is a value the stub was given. A real reading of 0.01 would mean, by the
[NVML definition][nvml], that one or more kernels ran for about 1 percent of
the sample period, and it would say nothing about how many of the GPU's SMs
those kernels used.

#### Step 14: the footprint

This step measures the lab before the hang, with every Pod running. It is not
a fault. It answers one question: will a reader's machine hold the lab?

```bash
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' "$NODE"
cat /proc/pressure/memory
docker exec "$NODE" sh -c 'cat /sys/fs/cgroup/memory.peak' | awk '{printf "the node container peak: %.0f MiB\n", $1/1048576}'
docker exec "$NODE" awk '$1 == "anon" || $1 == "file" || $1 == "kernel" {printf "the node container now: %s %.0f MiB\n", $1, $2/1048576}' /sys/fs/cgroup/memory.stat
docker exec "$NODE" crictl stats -o json | jq -r '[.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p12-24-")) | {n: (.attributes.labels["io.kubernetes.pod.name"] | sub("-[0-9a-f]{9,10}-[a-z0-9]{5}$"; "") | sub("-[a-z0-9]{5}$"; "")), m: (.memory.workingSetBytes.value | tonumber)}] | (sort_by(.n)[] | "\(.n): \(.m / 1048576 | round) MiB working set"), "the lab pods together: \(map(.m) | add / 1048576 | round) MiB"'
```

<!-- gate: output -->

```text
p12-24-obs-control-plane: 1.695GiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=1805
full avg10=0.00 avg60=0.00 avg300=0.00 total=11
the node container peak: 4186 MiB
the node container now: anon 1540 MiB
the node container now: file 2421 MiB
the node container now: kernel 179 MiB
dcgm-exporter-stub: 13 MiB working set
gpu-busy: 4 MiB working set
kube-state-metrics: 11 MiB working set
prometheus-server: 41 MiB working set
rank-0: 301 MiB working set
rank-1: 305 MiB working set
rank-2: 314 MiB working set
the lab pods together: 990 MiB
```

Docker reports the node container at 1.695 GiB of 15.61 GiB. Memory pressure
is close to zero: `some` and `full` both show avg10 at 0.00, with cumulative
stall totals of 1805 and 11 microseconds. The node container peaked at 4186
MiB. Most of that peak is file cache, 2421 MiB, left by importing the training
image, and the kernel can reclaim it. Anonymous memory is 1540 MiB and kernel
memory is 179 MiB. The lab Pods together use 990 MiB: 301, 305 and 314 MiB for
the three ranks, 41 MiB for Prometheus, 13 MiB for the stub, 11 MiB for
kube-state-metrics and 4 MiB for gpu-busy. The node and its Pods come to about
1.7 GiB steady, which is well inside the 4 GB of free memory the guide asks of
a reader, and the part that varies from one machine to the next is the cache.

#### Step 15 (deliberate): a hang

This step is deliberate. It stops one worker so the job hangs, and it shows
what the alerts and the Pod phases look like meanwhile. The stop works because
a shell is PID 1 of the container and the worker is its child (see
[A hang](#a-hang)). The script prints how long each alert took, counted from
the stop.

```bash
kubectl -n "$NS" exec rank-1 -- sh -c 'kill -STOP $(cat /tmp/worker.pid); grep State /proc/$(cat /tmp/worker.pid)/status'
echo "steps per second:"; byrank 'sum by (rank) (rate(train_steps_total[30s]))'
echo "training goodput:"; pq 'job:train_goodput:ratio' '.data.result[0].value[1] | tonumber * 1000 | round / 1000'
echo "age of the newest checkpoint, seconds:"; pq 'time() - max(train_checkpoint_last_success_timestamp_seconds)' '.data.result[0].value[1] | tonumber | round'
echo "alerts firing: $(firing)"
kubectl -n "$NS" get pods -l app=train -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,EXIT:.status.containerStatuses[0].state.terminated.exitCode
kubectl -n "$NS" logs rank-0 | tail -n 1 | sed -E 's/^t=[0-9.]+ //; s#\[[^]]*/gloo/#[gloo/#'
kubectl -n "$NS" logs rank-2 | tail -n 1 | sed -E 's/^t=[0-9.]+ //; s#\[[^]]*/gloo/#[gloo/#'
echo "alerts firing: $(firing)"
```

<!-- gate: output -->

```text
State:  T (stopped)

TrainNoProgress fired 63 s after the fault
TrainRankScrapeFailing fired 63 s after the fault
TrainCheckpointStale fired 77 s after the fault
# ...
steps per second:
rank 0: 0
rank 2: 0
training goodput:
0
age of the newest checkpoint, seconds:
92
alerts firing: TrainCheckpointStale, TrainGoodputLow, TrainNoProgress, TrainRankMissing, TrainRankScrapeFailing

the stop was 77 s ago; the gloo timeout is 150 s, so the other ranks give up soon
# ...
NAME     PHASE     EXIT
rank-0   Failed    1
rank-1   Running   <none>
rank-2   Failed    1
rank=0 collective failed at step=2620: [gloo/transport/tcp/unbound_buffer.cc:78] Timed out waiting 150000ms for recv operation to complete
rank=2 collective failed at step=2620: [gloo/transport/tcp/unbound_buffer.cc:129] Timed out waiting 150000ms for send operation to complete

# ...
alerts firing: TrainRankScrapeFailing

check: the gloo timeout ended the job on the ranks that were not stopped: ok
failed checks: 0
## done
```

TrainNoProgress and TrainRankScrapeFailing fired 63 s after the stop, and
TrainCheckpointStale fired at 77 s. On rank 0 and rank 2 the step counter fell
to 0 per second, goodput fell to 0, and the newest checkpoint was 92 s old.
`kubectl get pods` shows what to expect: rank-1 is still Running, because the
stopped process has not exited, and the two ranks waiting on it are Failed
with exit code 1. The gloo timeout is 150 s (the log prints 150000 ms), and it
ended the job on rank 0 and rank 2 at step 2620. Once the job ended,
TrainRankScrapeFailing was the only alert still firing. The two Failed Pods
are the expected result of this step.

### Cleanup

The lab script sets a trap that removes the port-forward, the kind cluster,
the training image and the work directory. The script is
[labs/12-24.sh](../examples/security-lab/labs/12-24.sh). The run the numbers
come from is in
[evidence/12-24.txt](../examples/security-lab/evidence/12-24.txt).

### What did not work the first time

Each of these failed in a real run before it was fixed. The `up` label and
the bash 3.2 quoting bug showed up in local debug runs on Colima before the
first runner run, and none of those local runs is part of the recording.

- SIGSTOP did nothing while python was PID 1. The kernel ignores a SIGSTOP
  that an init process receives from inside its own PID namespace. The lab
  now runs a shell as PID 1, with python as its child.
- `up` carries no rank label. The first scrape-failing test and the summary
  named a label that did not exist. The rank now comes from a pod label that
  the lab builds from the DNS name.
- A missing-rank test needed the stale marker. A series that simply stops is
  still returned by queries for the five-minute staleness lookback, so the
  test ends the series with `stale`.
- The alert-wait helper broke under the bash 3.2 that ships with macOS. An
  escaped quote inside `$( )`, inside double quotes, made it report "did NOT
  fire" for alerts that had fired. A local Mac run found this before the runner
  run did.
- In the first runner run, step 9 printed no kube-state-metrics series,
  because the metric was not scraped yet. The step now waits for it.
- `until_fires` counted from the call, not from the fault, so three alerts
  reported 0 s.

Runner runs 1 and 2 passed every check. Run 3 is the recording that the
numbers in this chapter come from.

### What the lab showed

- Step 10: TrainStraggler fired at 49 s and named rank 1 alone. Rank 1
  computed for 0.254 s per step, against 0.064 s on the other two ranks.
- Step 11: TrainCommunicationBound fired at 55 s. Every rank spent about 0.70
  of its step in communicate, and TrainStraggler stayed quiet.
- Step 12: TrainInputBound fired at 54 s. The data share rose to between 0.665
  and 0.669 on every rank, and compute per step stayed near 0.08 s.
- Step 13: GPUAllocatedIdle fired at 284 s, on the GPU held by the idle
  notebook only. Deleting that Pod cleared it 6 s later.
- Step 15: the hang was detected at 63 s. The gloo timeout of 150 s then ended
  the job on rank 0 and rank 2, and rank-1 stayed Running.

The lab does not show everything. It has no GPU: the utilisation values come
from a stub exporter, and the GPU utilisation in step 13 is made up for the
test. It has no NCCL, and it runs three ranks on one node, so no traffic
crosses a real network. Its windows and timeouts are scaled down. The MFU is a
stand-in, and the footprint in step 14 is one machine. Use the steps to learn
what each alert looks like and which Pods change state. Do not read the
numbers as sizing advice for a real training job.

## Cited, not run

The lab ran gloo on CPU, on one kind node, with three ranks. Its GPU series
came from the stub exporter of [12.12][c1212], not from a GPU. Several things
this chapter says go further than that. Each one below names its source, the
reason it was not run, and what a GPU cluster would run to confirm it.

- **DCGM profiling fields on a real slow job.** The `DCGM_FI_PROF_*` names
  and IDs (SM, occupancy, tensor pipe, DRAM, graphics engine) are in the
  [DCGM field ID reference][dcgm-fields] and
  dcgm-exporter's [default counters file][dcgm-default]. Profiling conflicts
  with Nsight tools ([feature overview][dcgm-overview]). Not run: the stub
  exporter has none of these series. On a GPU node, run the real exporter
  beside a job with a slow loader and read which fields move with step time.
- **`DCGM_FI_DEV_GPU_UTIL_RATIO` reading high on a job doing little useful
  work.** The definition is NVML's, in [nvmlUtilization_t][nvml]. Not run:
  the stub's 0.92 is made up. The chapter's statements that a one-block
  kernel reads as busy, and that a spinning collective kernel counts as
  running, are inferences from that definition. On a GPU, run a kernel that
  uses one block and compare the figure with the SM and tensor fields.
- **NCCL watchdog timeouts and `TORCH_NCCL_ASYNC_ERROR_HANDLING`.** The
  values 0 to 3 and the default of 3 are on the PyTorch
  [environment variable page][pt-env], and the watchdog is described in the
  [Flight Recorder write-up][fr]. Not run: the lab has no NCCL and no GPU. On
  a GPU job with one stopped rank, set each value and record what the other
  ranks do after the timeout.
- **Flight Recorder dumps and `fr_trace` analysis.**
  `TORCH_NCCL_TRACE_BUFFER_SIZE`, `TORCH_NCCL_DUMP_ON_TIMEOUT`, the dump file
  variable (`TORCH_NCCL_DEBUG_INFO_TEMP_FILE` on the 2.15 reference page,
  `TORCH_FR_DUMP_TEMP_FILE` in the [tutorial][fr-tutorial]) and the
  `torchfrtrace` analyser. Not run: the recorder is NCCL-only, and the lab
  uses a per-phase timer instead. On a GPU job, enable the buffer, force a
  timeout, analyse the dump and check which variable name the installed
  version reads.
- **CoreWeave GPU straggler detection.** A product, cited in one line, from
  its [SUNK documentation][cw-enable], the [straggler detection
  page][cw-straggler] and the [job monitoring tutorial][cw-monitor]. The
  pages are partly behind a login, so the chapter states no thresholds. On a
  SUNK cluster, compare its flags with the phase shares this chapter builds,
  where you have access.
- **MFU of a real run against a datasheet peak.** The lab's MFU divides by a
  peak measured on the CPU at start. The definition is in
  [12.22][c1222-mfu], and the [PaLM paper][palm] introduced MFU. On a GPU
  run, divide the achieved model FLOP/s by the datasheet peak of the card.
- **`tc netem` against RDMA or InfiniBand, and more than three ranks or one
  node.** The [tc-netem manual][netem] documents the qdisc on a kernel
  network device. Not run: RDMA bypasses the kernel network stack, so the
  qdisc would not see that traffic, and the lab has one kind node and 3
  ranks. On a real fabric, inject the equivalent fault at the fabric and
  read the same phase shares.
- **CUDA out of memory inside a process, and an engine that cannot allocate
  its KV cache.** Owned by [12.17][c1217-oom], which runs the `OOMKilled`
  case and cites the other two. Linked, not repeated.
- **A real dcgm-exporter adding `namespace`, `pod` and `container` labels
  through its Kubernetes mapping.** The lab's stub gets them from a
  Prometheus relabel rule, as [12.08][c1208] does. On a GPU node, deploy the
  real exporter with its Kubernetes mapping enabled and check that the rule
  of this chapter joins without the relabel.

## How it works under the hood

The lab's job is a small data-parallel training loop over three ranks, using
the gloo backend on CPU. Each step has three phases: the data phase, the
compute phase and the collective, which is the all-reduce that averages the
gradients. The metrics come from counters the training loop updates once per
step and a scrape endpoint in the same process.

### Why every rank waits for the slowest

The all-reduce is a synchronous barrier. A rank that finishes its compute
phase sends its gradients into the collective and then waits. No rank can
start the next step until every rank has contributed. The step therefore ends
at the same moment on every rank, so the step time is the same everywhere by
construction. One rank's step time tells you nothing about which rank is
slow.

The split between phases does tell you. A slow rank spends more time in its
compute or data phase. The other ranks spend more time in the collective,
waiting for it. The chapter's alerts read these phase shares. They do not
read each rank's step time, because that number is equal across ranks.

The lab used gloo. When a peer stops answering, the waiting rank's receive or
send hits the process group timeout, which the lab set to 150 s with
`--pg-timeout 150`. Step 15 shows the two messages the surviving ranks
logged: `Timed out waiting 150000ms for recv operation to complete` from rank
0, which was waiting to receive, and `... for send operation ...` from rank 2,
which was waiting to send, both at step 2620. The 150 s is the lab's value. It
is not a PyTorch default, which is 30 minutes for gloo.

### Why a stopped process fails its own scrape

`kill -STOP` sends SIGSTOP to the worker process. The kernel stops every
thread in that process, including the thread that answers the scrape on
`/metrics`. The training loop stops too. The process still exists and still
holds its Pod, so the Pod's phase does not change. Two signals fire together.
The counter stops, which is the progress alert. The scrape fails, which is
the rank alert. The scrape failure is the one that names the rank, because
the stopped rank is the only one that stops answering. The checkpoint alert
fires later, because the last checkpoint ages. Step 15 shows the order: 63 s,
63 s and 77 s.

The stop only works because a shell is PID 1. The kernel ignores a signal
sent to the init process of a PID namespace from inside that namespace, so a
`kill -STOP` run through `kubectl exec` against a PID 1 Python does nothing,
and that is what the lab's first attempt showed.

### What a resize changes in the cgroup

An in-place resize changes the limits of a running container without a
restart. Kubernetes requests it through the Pod's `resize` subresource, and
the feature became GA in v1.35 ([resize blog][resize-blog]). For CPU, the
kubelet writes the new limit into the container's cgroup. The v2 file
`cpu.max` holds two numbers: the quota and the period, both in microseconds.
With the usual 100 ms period, a limit of 250m is a quota of 25000, so the
file reads `25000 100000`: 25 ms of CPU time in every 100 ms. That is
arithmetic from the limit, not a value the recorded run printed. In a test on
kind during the lab's development, the file changed within about a second of
the patch and the restart count stayed 0.

The cgroup file lives on the node. The kubelet writes it, and a Pod cannot
change its own limit this way. The other ranks slow down only through the
barrier, because their own limits did not move.

### Where netem sits

`tc netem` is a queueing discipline, or qdisc. It attaches to a network device
and delays, drops or reorders the packets that leave through it. The lab
attached it to the host-side end of rank 2's veth pair. The qdisc sits on that
device's egress. The device lives in the network namespace of the kind node
container, not in the Pod's own namespace. The Pod has only the other end of
the pair.

That placement explains the command path. `tc` has to run in the namespace
that holds the device, so the lab runs it inside the node container. A Pod
without `NET_ADMIN` cannot change a qdisc even for its own interface, and
it cannot reach the host-side end at all. The module is `sch_netem`, which
the runner's kernel loaded on demand when the lab's probe added the qdisc.
Source for the syntax: [tc-netem(8)][netem].

## Production notes

> **In production:** the scrape interval must be well under one step time of
> the job, and a rate window must cover several steps. The lab reads steps per
> second over a 30 s window with a 5 s scrape. A window shorter than a step
> reads zero on a slow rank for reasons that have nothing to do with a fault.
> A job whose steps take seconds needs a 15 s scrape and windows of minutes.

> **In production:** choose the `for:` duration of each alert from two limits.
> It must be long enough that one slow scrape does not page anyone. It must be
> short enough to fire before the process group timeout ends the job. In the
> lab two alerts fired 63 s after the fault and one fired at 77 s, and the
> ranks failed when the 150 s gloo timeout passed.

> **In production:** every metric here carries a `rank` label, so series grow
> with the world size. Keep per-rank labels to what the alerts read. Do not add
> labels for the Pod's UID or for values that change on every restart.

> **In production:** route the alerts through the paths in
> [06.08][c0608]. A job-level progress alert and a rank-level scrape alert
> should go to the same owner, but with different severity, as in the rules
> file: `TrainNoProgress` is critical and `TrainRankScrapeFailing` is a
> warning. The rank alert names a Pod that someone must replace.

> **In production:** alert on phase shares, not on one rank's step time. Step
> time is the same on every rank, so a comparison between ranks shows nothing.
> A rise in one rank's compute per step, or in the collective share of the
> others, is the signal to act on.

> **In production:** run Flight Recorder with a buffer and with dump on
> timeout. Meta reports that it enables the dump on timeout for all jobs on
> most of its training stacks ([blog][fr]). The two switches are
> `TORCH_NCCL_TRACE_BUFFER_SIZE`, which must be above 0, and
> `TORCH_NCCL_DUMP_ON_TIMEOUT`. Point the dump at the `emptyDir` mount from
> the baseline, because the root filesystem is read-only, and treat the dump
> as sensitive: it holds call stacks and tensor sizes. The two PyTorch pages
> name the dump file variable differently, so check the version you run. The
> lab did not exercise Flight Recorder: the pages describe it for the NCCL
> watchdog, and the lab ran gloo.

> **In production:** set the checkpoint-age alert from the checkpoint interval
> you chose in [12.21][c1221-interval], not from a fixed number. Step 15 shows
> a 92 second age on a stopped job. A healthy job's age sits below its
> interval, so the threshold is a multiple of that interval.

> **In production:** the hardware alerts in [12.12][c1212] cover the common
> causes of one slow GPU, such as a failing or a throttling device. This
> chapter does not repeat them. When an alert fires on one rank, check those
> first, before you read the phase shares.

> **In production:** an idle GPU needs an owner and an expiry. Name the owner
> from the Pod's labels, and set a date after which the allocation is
> reclaimed or the exception lapses. An allocated GPU with no owner is a
> finding, not a metric to ignore.

## Quick Reference

**The alert expressions.** The rules are in `training-alerts.rules.yml` and
`gpu-efficiency.rules.yml`. The lab's windows are 30 s and every alert holds
for 30 s (1 minute for `GPUAllocatedIdle`).

```promql
# TrainRankScrapeFailing
up{job="train"} == 0

# TrainRankMissing
count by (job) (train_steps_total)
  < max by (job) (max_over_time(train_world_size[10m]))

# TrainStraggler
job_rank:train_compute_seconds_per_step:ratio
  / on (job) group_left
quantile by (job) (0.5, job_rank:train_compute_seconds_per_step:ratio)
  > 1.5

# TrainCommunicationBound
quantile by (job) (0.5,
  job_rank_phase:train_phase_share:ratio{phase="communicate"}) > 0.5
and on (job)
(max by (job) (job_rank:train_compute_seconds_per_step:ratio)
  / min by (job) (job_rank:train_compute_seconds_per_step:ratio) < 1.3)

# TrainInputBound
quantile by (job) (0.5,
  job_rank_phase:train_phase_share:ratio{phase="data"}) > 0.4

# TrainNoProgress
max by (job) (rate(train_steps_total[30s])) == 0

# TrainCheckpointStale
time() - max by (job) (train_checkpoint_last_success_timestamp_seconds)
  > 3 * max by (job) (train_checkpoint_interval_seconds)

# TrainGoodputLow
job:train_goodput:ratio < 0.5

# GPUAllocatedIdle
(avg_over_time(DCGM_FI_DEV_GPU_UTIL_RATIO[2m]) < 0.05)
and on (namespace, pod)
(sum by (namespace, pod)
  (kube_pod_container_resource_requests{resource="nvidia_com_gpu"}) > 0)
```

**The rank Pod's baseline, as a fragment.** The metrics port is the only port
the training namespace's NetworkPolicy opens to Prometheus:

```yaml
spec:
  hostname: rank-0
  subdomain: train           # the headless Service gives it a DNS name
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: trainer
      ports:
        - {name: metrics, containerPort: 9100}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
```

**Commands.**

```bash
# check and test the rules, from the directory that holds the files
promtool check rules training-alerts.rules.yml gpu-efficiency.rules.yml
promtool test rules training-alerts.test.yaml gpu-efficiency.test.yaml

# resize a running container's CPU in place (server 1.33 or later)
kubectl -n "$NS" patch pod rank-1 --subresource resize --patch \
  '{"spec":{"containers":[{"name":"trainer","resources":{"requests":{"cpu":"125m"},"limits":{"cpu":"250m"}}}]}}'

# a kernel-level delay on a Pod's host-side veth: run it where you may debug
# the node, never from the Pod (the lab runs it with docker exec on a kind node)
tc qdisc add dev "$VETH" root netem delay 25ms
tc qdisc del dev "$VETH" root
```

**Environment variables.**

- `TORCH_NCCL_ASYNC_ERROR_HANDLING`: 0 to 3, default 3.
- `TORCH_NCCL_TRACE_BUFFER_SIZE`: 0 disables Flight Recorder, above 0 enables
  it.
- `TORCH_NCCL_DUMP_ON_TIMEOUT`: set it with a buffer size above 0.
- `TORCH_NCCL_DEBUG_INFO_TEMP_FILE`: dump file, per the 2.15 page.
- `TORCH_FR_DUMP_TEMP_FILE`: dump prefix, per the tutorial. Its default is
  `/tmp/nccl_trace_rank_`.

The tutorial's default buffer is 2000 entries. In a Pod with a read-only root
filesystem, point the dump at a writable `emptyDir`. The process group
timeout defaults to 10 minutes for NCCL and 30 minutes for other backends.

**Checklist.**

- The scrape interval is well under one step, and each rate window covers
  several steps.
- Each alert has a `for:` duration shorter than the process group timeout.
- Per-rank labels are limited to what the alerts read.
- Every alert routes to an owner in [06.08][c0608].
- Alerts compare phase shares and compute per step, not one rank's step time.
- The metrics port is open to Prometheus only, under default-deny.
- Flight Recorder has a buffer and dump on timeout, with the dump on a
  writable volume that has the access of the logs.
- The checkpoint-age threshold follows the interval from
  [12.21][c1221-interval].
- The idle-GPU rule names an owner and an expiry.
- Node-level fault injection is done by whoever may debug the node, on a
  disposable cluster, and never by giving a Pod `NET_ADMIN`.

## Test your understanding

1. **Security.** Why does the lab run `tc` from inside the kind node container
   rather than from a Pod, and what does `docker exec` into a node imply?

2. **Step time.** Why does every rank show the same step time in this lab, and
   what does that mean for the alerts you write?

3. **Slow node or slow network.** A job's phase shares show the compute share
   rising on one rank while the communicate share rises on the others. Is
   that a slow node or a slow network? What would the shares look like for
   the other case?

4. **SIGSTOP on PID 1.** Why does the lab keep a shell as PID 1 and run the
   worker as its child? What does a hang look like in `kubectl get pods`?

5. **Utilisation.** A GPU reads 92 percent utilisation for an hour. What can
   it still waste, and which fields would tell you?

6. **The idle rule.** Why does the idle-GPU rule join kube-state-metrics
   series, when the GPU series already exist?

### Answers

1. The qdisc must sit on the host-side end of the veth pair, which lives in
   the node container's network namespace. A Pod's own namespace holds only
   the other end. Attaching a qdisc takes `NET_ADMIN`, and the lab's Pods
   drop every capability: step 11 printed `capabilities added:` with nothing
   after it. So the lab runs `tc` in the node container, where the device is
   visible. A `docker exec` into a node means the caller can reach the Docker
   daemon, and access to that daemon is root on the machine. That is
   acceptable on a disposable lab cluster and never on a shared node. In
   production, node-level changes go through whoever may debug nodes (see
   [19.03][c1903]), not through a capability handed to a workload.

2. The all-reduce is a barrier. Every rank's step ends when the last rank's
   gradients arrive, so the step time is equal on all ranks. A per-rank step
   time alert therefore compares equal numbers and says nothing about which
   rank is slow. Alert on the phase split and on compute seconds per step.

3. A slow node shows its own compute rising, and the other ranks show their
   communicate share rising while they wait for it: in the lab, compute of
   0.254 s on one rank against 0.064 s, and communicate shares of 0.105
   against 0.768. A slow network leaves compute flat and equal on every rank
   (0.073 to 0.074 s in the lab) and raises the communicate share on all of
   them (about 0.70). Check which rank's compute moved before you decide.

4. The kernel ignores SIGSTOP sent to PID 1 from inside its own PID
   namespace. With a shell as PID 1 and the worker as its child, the signal
   reaches the worker. A hang looks like `Running` with no exit code, which
   is what rank 1 showed in step 15, and the other ranks stay `Running` too
   until the gloo timeout turns them to `Failed` with exit code 1.
   `kubectl get pods` cannot show the hang itself. You need the step counter
   and the scrape.

5. Utilisation counts the time at least one kernel was running. It does not
   count how many SMs, tensor pipes or memory channels were busy, so a GPU
   at 92 percent can run kernels that use a small part of it (an inference
   from NVML's definition, not run here). A starved loader leaves gaps
   between kernels instead, and MFU falls with the data share rising. The
   profiling fields (SM utilisation, occupancy, tensor pipe, DRAM) say how
   much of the hardware was used, and the phase split says where the step
   time went.

6. The DCGM series identify the GPU, not the Pod that asked for it, and a GPU
   that no Pod holds is capacity, not a waste. The rule needs
   `kube_pod_container_resource_requests`, which carries the namespace, Pod
   and resource, to keep only GPUs held by a Pod that requested one, and to
   name that Pod. Step 13 shows it: after the Pod was deleted the alert
   cleared in 6 s while the stub still reported 0.01. The metric's page
   suggests `kube_pod_resource_request` from kube-scheduler as the more
   precise source, so check which one your cluster exposes.

## Further reading

- [Prometheus unit testing for rules][promtool-unit]: `promtool test rules`
  and the `input_series` syntax used in this chapter's unit tests.
- [PyTorch distributed][pt-dist]: process group timeouts and backends.
- [NCCL environment variables, in the PyTorch docs][pt-env]: the `TORCH_NCCL_*`
  settings.
- [Flight Recorder tutorial][fr-tutorial] and the
  [Flight Recorder write-up][fr]: traces, dumps and the desync finding.
- [DCGM field IDs][dcgm-fields] and the [DCGM feature overview][dcgm-overview]:
  profiling series and their sampling.
- [NVML utilization][nvml]: what the utilisation fields measure.
- [kube-state-metrics pod metrics][ksm-pod]: the request series the idle rule
  joins.
- [In-place Pod resize, GA][resize-blog]: the resize subresource and its
  status.
- [tc-netem(8)][netem]: the netem qdisc and its options.
- [CoreWeave straggler detection][cw-straggler]: a managed version of the
  straggler check, for SUNK clusters only.
- [PaLM: Scaling Language Modeling with Pathways][palm]: the definition of
  MFU.
- Betsy Beyer, Chris Jones, Jennifer Petoff and Niall Murphy (eds.), Site
  Reliability Engineering: How Google Runs Production Systems, O'Reilly, 2016.
  Chapter 6, "Monitoring Distributed Systems", on alerting on symptoms and
  keeping a signal for each of them, which is the shape of the rules in this
  chapter.
- [12.12][c1212]: GPU fleet operations and the stub DCGM exporter.
- [12.21][c1221]: training goodput and the checkpoint interval.
- [12.22][c1222]: MFU and wall-clock accounting.
- [12.17][c1217-oom]: triage of out-of-memory failures on GPUs.
- [06.01][c0601]: observability metrics.
- [06.08][c0608]: platform alerting and routing.
- [19.02][c1902]: cgroups, CPU throttling and pressure.

[c0206]: ../02-networking/06-network-policies.md
[c0601]: ../06-production-readiness/01-observability-metrics.md
[c0608]: ../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md
[c1202]: 02-gpus-and-accelerators.md
[c1205]: 05-notebooks-and-interactive.md
[c1208]: 08-ml-platform-cost-and-mlops.md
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
[c1222]: 22-collectives-parallelism-and-the-gpu-fabric.md
[c1222-mfu]: 22-collectives-parallelism-and-the-gpu-fabric.md#wall-clock-and-mfu-defined-once
[c1901]: ../19-running-kubernetes-yourself/01-kubelet-configuration-and-eviction.md
[c1902]: ../19-running-kubernetes-yourself/02-cgroups-throttling-and-pressure.md
[c1903]: ../19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51084937319
[nvml]: https://docs.nvidia.com/deploy/nvml-api/api/structnvmlUtilization__t.html
[pt-dist]: https://docs.pytorch.org/docs/2.15/distributed.html
[pt-env]: https://docs.pytorch.org/docs/2.15/torch_nccl_environment_variables.html
[fr]: https://pytorch.org/blog/flight-recorder-a-new-lens-for-understanding-nccl-watchdog-timeouts/
[fr-tutorial]: https://docs.pytorch.org/tutorials/unstable/flight_recorder_tutorial.html
[dcgm-fields]: https://docs.nvidia.com/datacenter/dcgm/latest/dcgm-api/dcgm-api-field-ids.html
[dcgm-default]: https://github.com/NVIDIA/dcgm-exporter/blob/main/etc/default-counters.csv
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
