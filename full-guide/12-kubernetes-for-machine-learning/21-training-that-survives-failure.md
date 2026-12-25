# Training that survives failure: restarts, checkpoints and training goodput

> A large training run is interrupted all the time. It survives when the state
> it needs outlives the Pod, and when the controllers decide what a failure
> restarts and what that restart costs.

**Estimated time:** ~60 min read · ~20 min hands-on (the lab is scripted; the
runner job took about 17 minutes)

**Prerequisites:**

- [12.03](03-batch-and-gang-scheduling.md): gang scheduling, JobSet and Kueue
- [12.04](04-distributed-training.md): distributed training and its operators
- [12.12](12-gpu-fleet-operations.md): the torch CPU image recipe and gloo
- [12.16](16-sharing-a-gpu-fleet.md): Kueue preemption
- [01.07](../01-core-workloads/07-jobs-and-cronjobs.md): Jobs and
  `podFailurePolicy`
- [03.04](../03-config-and-storage/04-persistent-storage.md): persistent
  volumes
- [05.02](../05-security/02-pod-security.md): Pod Security and the baseline

**You'll know after this:**

- say why a restart is cheap only when the checkpoint sits on a volume that
  outlives the Pod
- name the controller that owns a failure, and what its failure policy
  restarts
- tell an eviction that spends the restart budget from one that does not, and
  say why a plain `kubectl delete pod` is the first kind
- say what Kueue does when it preempts a training run, and what it leaves to
  the framework
- write a checkpoint commit protocol that a torn save cannot corrupt
- work out a checkpoint size, a write time, a Young and Daly interval and a
  spare pool, and say which inputs have to be measured
- name the threats that stop a run from making progress, and the control for
  each one

<!-- tags: ml, training, checkpoints, jobset, kueue, fault-tolerance -->

This chapter runs on a CPU stand-in. Two CPU ranks run `torchrun` over gloo in
the torch 2.15.0+cpu image of [12.12](12-gpu-fleet-operations.md). torch
2.15.0 is 12.12's pin; 2.16.0 appeared on 2026-12-17 and was not run. Nothing in
it measures a GPU, NCCL or real storage speed: the writer is throttled to
20 MiB/s to stand in for a slow tier, and the sizes and timings in every
captured block are those of a model small enough to train on a runner. The
cluster is a kind cluster that the lab creates for itself. The lab ran on a
GitHub Actions runner and touched no cloud account.


## Why this exists

Failures in a large training run are routine, not rare. The Llama 3 report
gives a measured case. Over a 54-day snapshot of pre-training, the run had 466
job interruptions: 47 planned and 419 unexpected. About 78 percent of the
unexpected ones were attributed to confirmed or suspected hardware issues, and
GPU problems were the largest category at 58.7 percent of them. Even so, the
report says the run reached "higher than 90% effective training time". It
defines effective training time as the time spent on useful training over the
elapsed time ([Llama 3][llama3], section 3.3.4).

The paper's Table 5 has a Faulty GPU row with 148 interruptions and 30.1
percent. 148 of 419 is 35.3 percent, so the row and its percentage do not
agree. This chapter uses only the totals in the text: 466, 47 and 419.

The lesson for a platform team is that the restart path has to work as well as
the training code does. A run that loses a node should come back from its last
good checkpoint without a person, and every restart should cost a known amount
of the restart budget. The paper also says checkpoint state ranges from 1 MB
to 4 GB per GPU, so a checkpoint is not a small side file. Saving one takes
time away from training, and loading one takes time before training resumes.

This chapter follows that path. It asks which object restarts, what state the
new Pod finds when it starts, and what keeps the restart count honest.

Training goodput, the measure this chapter uses, is defined
[below](#training-goodput-defined-once). It is not the same number as request
goodput, a different measure that [12.13](13-operating-an-inference-engine.md)
covers.

## Mental model

Three layers each make one decision. Keep them separate in your head, because
each one has its own fields and its own failure modes.

- **The framework saves state.** PyTorch Distributed Checkpoint (DCP) has each
  rank save its local shards. A load reads the least data it needs, and DCP
  handles load-time resharding, so a checkpoint saved by one cluster topology
  can be loaded into another ([DCP docs][dcp]).
- **The workload controller decides what a failure restarts.** A Job's
  `podFailurePolicy` turns a Pod failure into a Job decision. It needs
  `restartPolicy: Never` on the Pod template. A JobSet's `failurePolicy` decides
  whether the whole JobSet restarts, one child Job restarts, or the JobSet
  fails. Kubeflow Trainer's `TrainJob` has no `failurePolicy` field of its own.
  Its runtime template is a full JobSet spec, so the policy is set there.
- **Kueue decides who gets capacity back.** When Kueue preempts a TrainJob, it
  suspends it. When quota is available again, Kueue admits it and the run
  resumes from its last checkpoint. Kueue does not know what the checkpoint
  contains. The framework has to write it, and the workload has to find it.

A restart is cheap only when the state it needs is on a volume that outlives
the Pod. A checkpoint on the Pod's own disk goes away with the Pod. A checkpoint
on a volume that survives lets the replacement rank load it and continue. The
volume does not have to be fast to be correct, but a slow one makes every save
and load longer, so the interval between saves has to account for it.

Two JobSet facts shape the design. The default action for a failure that
matches no rule is `RestartJobSet`. It recreates the whole JobSet, and the
restart counts toward `maxRestarts` ([JobSet failure policy][jobset-fp]).
Second, a Pod removed through the Eviction API gets a `DisruptionTarget`
condition with the reason `EvictionByEvictionAPI`. A plain `kubectl delete pod`
does not get that condition, so a rule on `DisruptionTarget` does not match a
plain delete. The reasons are listed on the [disruptions page][disruptions].

Torch's elastic agent has its own budget. In torchrun, a failed worker group
spends one of `--max-restarts`. A membership change, where a healthy group sees
new nodes waiting, restarts the workers without spending it
([api.py][torch-api]). So a node that joins late does not use up the budget
that protects against a crash loop.

## Threats and controls

The threats here belong to a training run on a cluster. Each one is a way the
run stops making progress, or makes progress it cannot prove.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| Node loss takes a rank and its local disk with it | Checkpoints on a volume that outlives the node, and a restart that the JobSet policy allows. The lab's local-path volume is node-local, so it shows the protocol and not a node loss. On a real node loss the Pod stays until the 300 s default toleration runs out ([taint-based evictions][taint-eviction]), a wait the drills skip | [12.12](12-gpu-fleet-operations.md) for the fleet |
| Eviction and drain stop a rank during normal maintenance | A rule on `DisruptionTarget` in the Job's `podFailurePolicy`, so the JobSet restart can skip `maxRestarts` | [01.07](../01-core-workloads/07-jobs-and-cronjobs.md) and [06.05](../06-production-readiness/05-reliability-and-disruptions.md) |
| Preemption by a higher-priority workload | Kueue suspends and re-admits the TrainJob, and the run resumes from its last committed checkpoint | [12.03](03-batch-and-gang-scheduling.md) for queues |
| A hung rank blocks every other rank in a collective | A process-group timeout turns the hang into a failure the controller can count, and `activeDeadlineSeconds` bounds it from outside | Drill 5. The GPU watchdog is listed under [Cited, not run](#cited-not-run) |
| Slow storage makes each save and load longer than the interval | Asynchronous saves that stage to CPU memory, and a measured save time against the interval. Step 11 has the CPU caveat | [03.04](../03-config-and-storage/04-persistent-storage.md) |
| A torn checkpoint, half written when the rank dies | A commit protocol: write to `*.partial`, rename, update `latest`, and load only what `latest` names | The commit protocol, below |
| A restart loop burns the whole budget on one bad node | A bounded `maxRestarts`, and an ignore-budget action only for the eviction path | The restart ladder, below |
| Anyone who can write to the checkpoint volume can change model weights, and the next resume loads them | The volume is mounted only into the training Pods, in a namespace at `restricted`, with a default-deny NetworkPolicy around the ranks. None of these checks the contents of a checkpoint, so the control is who may mount the claim, plus a checksum or signed manifest. The lab applies the mount, the `restricted` level and the NetworkPolicy, and does not test who may mount the claim or a checksum | [12.04](04-distributed-training.md) denies traffic from outside the group, [02.06](../02-networking/06-network-policies.md), [05.02](../05-security/02-pod-security.md) and test question 5 |
| Operator RBAC lets someone change a runtime template for every run that uses it | Least-privilege RBAC on `TrainingRuntime` and `ClusterTrainingRuntime`, since the template sets the restart policy. Named here and not exercised by the lab | [05.01](../05-security/01-authn-authz-rbac.md) |

## Diagrams

### The restart ladder

Each layer takes one action when a failure reaches it. A failure moves up the
ladder only when the layer below does not handle it.

```mermaid
flowchart TD
    A["Pod fails<br/>container exit, node loss or eviction"] --> B
    B["Job: podFailurePolicy<br/>FailJob: Job Failed"] --> C
    C["JobSet: failurePolicy<br/>default RestartJobSet"] --> D
    D["TrainJob: no failure policy field<br/>the runtime template decides"]
```

The Job layer's `FailJob` action marks the Job Failed with the reason
`PodFailurePolicy`. The JobSet layer can match that reason with a rule on
`onJobFailureReasons`. A rule on the reason `PodFailurePolicy` can pick
`RestartJobSetAndIgnoreMaxRestarts`, which bumps the restart counter without
counting toward the budget. Use it only for the eviction path.

The `RestartJob` action restarts one child Job and leaves the others alone. It
is alpha. The JobSet webhook refuses it while the `RestartJob` feature gate is
off, which is the default ([features.go][jobset-features]).

### The checkpoint commit protocol

The rename is the commit point. A loader reads only what `latest` names, so a
save that dies half way leaves a `*.partial` directory that nothing reads.

```text
  every rank has written its shard for step N
          |
          v
  step-N.partial/     all ranks write here; a crash leaves it behind
          |
          v
  rename to step-N/   the commit, done once every rank has finished
          |
          v
  latest              updated last, to name step-N
          |
          v
  delete all but the two newest step-*/ directories
```

Two details matter in practice. A rename onto a directory that already exists
and is not empty fails. A run that resumes from an older step and saves the
same step number again has to remove the old `step-N/` first, as the lab does.
The last step keeps two checkpoints, not one, so that a save which fails after
the rename still leaves an older good checkpoint to fall back to.

## The arithmetic of a checkpoint

A checkpoint is a copy of everything a training job needs to carry on:
the weights and the optimizer state. Before you choose how often to take
one, you need two numbers: how many bytes it holds, and how long it takes
to write. This section works both out with a small calculator. It needs no
cluster. Steps 2 to 5 of the lab run the calculator on its own, and their
captured output is quoted below. The numbers are arithmetic on inputs that
the lab chooses. They are formulas, not measurements of any fleet.

### What a checkpoint holds

The bytes per parameter come from the ZeRO paper. In mixed-precision Adam,
the fp16 parameters and the gradients take 2 bytes each. The optimizer also
keeps an fp32 copy of the parameters, the momentum and the variance, which
is 4 + 4 + 4 bytes. Section 3.1 of the paper calls that K = 12, so the
total is "2 + 2 + K = 16 bytes" per parameter. For GPT-2, with 1.5 billion
parameters, the paper says the memory requirement is "at least 24 GB"
([ZeRO, arXiv 1910.02054][zero], section 3.1).

Step 2 of the lab checks these figures. It runs the calculator's unit tests,
and the ZeRO and Llama 3 figures are among them:

> step 2: the calculators and their tests (the ZeRO paper and Llama 3
> figures are tests)

```bash
python3 --version
python3 -I -m unittest discover -s calc 2>&1 | tail -4
```

<!-- gate: output -->

```text
Python 3.14.4
----------------------------------------------------------------------
Ran 13 tests in 0.000s

OK

check: the calculator tests pass: ok
```

The calculator and its 13 tests are in `examples/checkpoint-calc`:
[`checkpoint_calc.py`](../examples/checkpoint-calc/checkpoint_calc.py) and
[its tests](../examples/checkpoint-calc/test_checkpoint_calc.py).
The commands in this section use the path `calc/`, as the lab transcript does.
The unit tests run with `python3 -I -m unittest discover -s calc`.

Every calculator command in the lab runs with `python3 -I`, which isolates
Python from the environment variables and the user site packages.

The calculator and its tests import only `argparse`, `math`, `sys` and
`unittest` from the standard library. The `Python 3.14.4` line is the
`python3` that was on the runner when the lab was recorded. It is not a pin:
the lab does not run Part A in a pinned image, unlike the training image
later. The tests passed on that version, and the lab did not try another.

### How long it takes to write

Step 3 sizes a 70 billion parameter model, then works out how long the write
takes on one gp3 volume at its published maximum:

> step 3: size, then write time, for a 70 billion parameter model on one
> gp3 volume at its published maximum

```bash
python3 -I calc/checkpoint_calc.py size --params 70e9
python3 -I calc/checkpoint_calc.py write --size-gb 980 --mibs 2000 --writers 1
python3 -I calc/checkpoint_calc.py write --size-gb 980 --mibs 2000 --writers 64
```

<!-- gate: output -->

```text
7e+10 parameters
  training-state  16 bytes/param  1,120.0 GB (1,043.1 GiB)
  mixed-adam      14 bytes/param  980.0 GB (912.7 GiB)
  optimizer-only  12 bytes/param  840.0 GB (782.3 GiB)
  weights-bf16     2 bytes/param  140.0 GB (130.4 GiB)
980 GB at 2000 MiB/s x 1 writer(s): 467 s (7.8 min)
980 GB at 2000 MiB/s x 64 writer(s): 7.3 s
```

The first four lines are the sizes. The 16 byte row is the full training
state in GPU memory, 1,120 GB: it counts the 2 bytes of gradients, and a
checkpoint does not keep gradients. The 14 byte `mixed-adam` row is the fp16
weights plus the 12 bytes of optimizer state, 980 GB. The 14 is this
chapter's assumption, not a figure from the ZeRO paper, which gives 16 for
training memory and no checkpoint size. It is a conservative size for a
checkpoint that can resume Adam: a framework that keeps the fp32 master copy
and the optimizer state can rebuild the fp16 copy from them, and checkpoint
12 bytes per parameter, the `optimizer-only` row. The 2 byte row is the bf16
weights alone, 140 GB, which can serve a model and cannot resume training.

The write times come from two more calls of the same script, `write
--size-gb 980 --mibs 2000` with `--writers 1` and with `--writers 64`. The
lab passes 980 GB, the checkpoint row, not 1,120 GB. The script divides the
size by the rate, which the lab sets to 2000 MiB/s, times the number of
writers.

- One writer: 467 s, about 7.8 minutes.
- 64 writers: 7.3 s.

The 7.3 s figure assumes the 64 writers add up to 64 times 2,000 MiB/s.
It is calculator arithmetic, not a measured write.

The rate matters more than the arithmetic. AWS gives a gp3 baseline of
125 MiB/s, included with the price. Throughput can be provisioned up to
2,000 MiB/s per volume, at 0.25 MiB/s per provisioned IOPS, with the
maximum at 8,000 IOPS or more and 16 GiB or more
([EBS gp3, AWS docs][gp3], read 2026-12-21). The lab uses the 2,000 MiB/s
maximum. Run the same command with `--mibs 125` to see the baseline for
yourself: the lab does not. This section cites gp3 only. The EFS and FSx for
Lustre throughput tables were not obtained, so this section does not compare
them.

### How often: the Young and Daly interval

If checkpoints are too rare, each failure throws away a long stretch of
work. If they are too frequent, the job spends its time writing. Two
classic first-order formulas pick a middle point. Let C be the write time
of one checkpoint, M the mean time between failures (MTBF), and R the time
to restart after a failure.

- Young: sqrt(2CM).
- Daly: sqrt(2C(M + R)), which adds the restart time.

The formulas here leave the checkpoint time out of the period, which is the
form the lab's calculator uses. Aupy, Robert, Vivien and Zaidouni write the
same two formulas with the checkpoint included in the period, T = sqrt(2 mu
C) + C for Young and sqrt(2 (mu + R) C) + C for Daly, where mu is the MTBF.
This section reads them from that paper
([Aupy et al., arXiv 1302.3752][aupy]). The
original papers were not fetched: Young (1974), Communications of the ACM
17(9), pages 530 to 531, and Daly, Future Generation Computer Systems 22(3),
2006 (online 2004), doi 10.1016/j.future.2004.11.016.

Step 4 applies the formulas to an example fleet. The example has a 60 second
write, a 10 hour MTBF and a 300 second restart. It is an example, not a
measurement of any real fleet.

> step 4: the Young and Daly interval, and what it does to training
> goodput (an example fleet, not a measurement)

```bash
python3 -I calc/checkpoint_calc.py interval --write-s 60 --mtbf-h 10 --restart-s 300
python3 -I calc/checkpoint_calc.py goodput --write-s 60 --mtbf-h 10 --restart-s 300
python3 -I calc/checkpoint_calc.py goodput --write-s 60 --mtbf-h 10 --restart-s 300 --interval-s 7200
```

<!-- gate: output -->

```text
Young  sqrt(2 C M)        = 2,078 s (34.6 min)
Daly   sqrt(2 C (M + R))  = 2,087 s (34.8 min)
interval 2,078 s (34.6 min): checkpoint cost 2.9%, failures 3.7%, training goodput 93.4%
interval 7,200 s (120.0 min): checkpoint cost 0.8%, failures 10.8%, training goodput 88.3%
```

The two formulas agree closely here. The restart time is small next to the
MTBF, so Daly's correction moves the interval by only 9 seconds. The
interval of 2,078 s, about 35 minutes, is the Young value. The 7,200 s row
is a longer interval, given for comparison.

### Training goodput, defined once

Goodput has one definition in this chapter, given here. It is a first-order
model of training time, not of requests. Within one interval
tau, a checkpoint costs C seconds, so the checkpoint share of time is C/tau.
A failure, on average every M seconds, costs the restart time R and about
half an interval of lost work, tau/2. So the failure share is (R + tau/2)/M.
Training goodput is one minus the two shares together:

    waste = C/tau + (R + tau/2)/M
    goodput = 1 - waste

The failure term is the time lost per restart, R + tau/2, divided by M. R is
everything between the failure and the first new step: detecting it,
rescheduling, starting the Pods and loading the checkpoint. The tau/2 is the
recompute, because a failure lands on average half way between two saves and
the work since the last save is done again. Drill 1 measures the two parts on
the stand-in. The kill to the first new step took 6 to 7 seconds, of which the
load was 0.12 seconds, and the steps lost were 0 and 9 of a 10-step interval.
These are the numbers of a model that loads in a fraction of a second.

The drills here are a floor for R, not an estimate of it. On a real node loss
the Pod is removed only after the not-ready or unreachable toleration runs out,
which is 300 s by default ([taint-based evictions][taint-eviction]). The drills
(a plain delete, an eviction) skip that wait. Measure R with a node-loss test,
and tune `tolerationSeconds` on the training Pods.

The lab's output agrees with that model. At 2,078 s the checkpoint share is
2.9 percent and the failure share is 3.7 percent. Their sum is 6.6 percent,
and 100 minus 6.6 is 93.4 percent. At 7,200 s, the checkpoint share falls to
0.8 percent, but the failure share rises to 10.8 percent. Goodput drops to
88.3 percent. A longer interval saves on writes and loses more to failures.

Llama 3 reports a related measure. It reports "higher than
90% effective training time", which it defines as the time spent on useful
training over the elapsed time ([arXiv 2407.21783][llama3], section 3.3.4).

From a real run the same ratio is useful steps times the step time, over the
wall-clock time, with steps that were recomputed after a restart counted once.
The calculator has the formula as `measured_goodput`. The lab does not run it,
because its steps are a few tenths of a second and its failures are injected.

Do not confuse this with the request goodput of
[12.13](13-operating-an-inference-engine.md). That chapter measures requests
that meet their target. The word is shared, and nothing else is.

### Fleet failure rates and a spare pool

Llama 3 reports 466 job interruptions in a 54-day snapshot of pre-training:
47 planned and 419 unexpected. About 78 percent of the unexpected
interruptions were attributed to confirmed or suspected hardware issues. The
model trained on up to 16K H100 GPUs, eight to a server, which works out
to up to 2,048 servers ([arXiv 2407.21783][llama3], section 3.3.4).
Table 5 of that paper does not add up for its faulty GPU row, so this
section uses only the text's totals.

Hardware failures are 78 percent of 419, which is 327. Spread over 2,048
servers and 54 days, that gives a rate of 0.00296 per server per day.

Step 5 turns the rate into a spare pool for 64 nodes:

> step 5: the Llama 3 figures, and a spare pool for 64 nodes

```bash
python3 -I calc/checkpoint_calc.py llama3
python3 -I calc/checkpoint_calc.py spares --nodes 64 --rate-per-node-day 0.00296 --repair-h 48 --risk 0.01
python3 -I calc/checkpoint_calc.py spares --nodes 64 --rate-per-node-day 0.00296 --repair-h 168 --risk 0.01
```

<!-- gate: output -->

```text
466 = 47 planned + 419 unexpected: True
unexpected: 7.76 per day, one every 3.09 h
hardware-attributed (78%): 327; per server per day (2048 servers): 0.00296
64 nodes, mean 0.379 nodes down at once: 2 spare(s) keep P(more than 2 down) <= 1%
64 nodes, mean 1.326 nodes down at once: 5 spare(s) keep P(more than 5 down) <= 1%
```

The last two lines are the spare pool. The two repair times in the step are
48 hours and 168 hours, and the calculator's risk target is 1 percent.
With a 48 hour repair, the mean number of nodes down at once is 0.379, and
2 spares keep the chance of more than 2 nodes down at 1 percent or less.
With a 168 hour repair, the mean is 1.326, and 5 spares are needed.

The mean is the arithmetic that sizes the pool. Nodes down at once is
`nodes x rate x repair time in days`. For 64 nodes at 0.00296 per node per
day, a 2 day repair gives 64 x 0.00296 x 2 = 0.379, and a 7 day repair gives
64 x 0.00296 x 7 = 1.326. The calculator models the count as Poisson with
that mean and returns the smallest pool whose chance of being exceeded is at
most the risk target. Repair time is the input to argue about: the same
fleet needs 2 spares at 48 hours and 5 at 168 hours.

A drain-and-replace rule for a fleet of this size follows from the numbers.
Hold the spares the calculator gives for your repair time. When a node fails,
cordon it, let the run restart onto a spare, and send the node to repair. The
node rejoins the pool only after an acceptance gate passes
([12.20](20-bringing-a-gpu-node-into-service.md) builds one, and
[12.12](12-gpu-fleet-operations.md) has the node health loop). The pool is
smaller while nodes are in repair, which is why the repair time sizes it. The
Poisson model assumes nodes fail independently. A switch or a rack takes
several nodes at once, and the pool needs its own margin for that. The rule is
derived from the arithmetic and is not run in the lab.

The spare counts are only as good as the rate. The rate comes from one
pre-training run on a different fleet. Your fleet will have its own rate,
which you can measure from your own incident records.

## What restarts a training run

A data-parallel run is one program spread over several Pods. Every rank holds
its share of the model and joins the same collectives at each step. When one
rank dies, its peers cannot finish the step, so the whole group has to start
again from the last checkpoint. Restarting only the Pod that died is not
enough.

A Job restarts the Pods it owns and knows nothing about the other Jobs in the
run. JobSet sits one level up. It treats the child Jobs of a run as one unit,
and its failure policy decides what a failed child means for the rest.

Two choices on the child Job decide whether JobSet ever sees a failure. Every
shape in this chapter sets `backoffLimit: 0` and `restartPolicy: Never`, so a
failed Pod fails its Job at once and the JobSet policy takes over. With a
higher `backoffLimit`, the Job controller replaces the failed Pod itself
([Job docs][jobdocs]). The child Job has then not failed, no JobSet rule
fires, and the surviving ranks are not restarted with it. The chapter does
not run that case. It is the reason the drills below set the limit to 0.

Drill 1 in the hands-on part runs the default. It gives each rank its own
child Job with `backoffLimit: 0`, no rules and `maxRestarts` set to 2. A plain
delete of one rank recreates both ranks, and each such restart spends one unit
of the budget. The third failure ends the run with
`Failed/ReachedMaxRestarts`. The output is in drill 1.

A checkpoint decides how much work a restart loses. The failure policy decides
whether a restart is spent from the budget. The rest of this section covers
the policy.

## The five JobSet actions

JobSet has five failure policy actions. When no rule matches, the default is
`RestartJobSet`.

| Action | What it does | Counts toward the budget |
|---|---|---|
| `FailJobSet` | Fails the whole JobSet. | Not a restart |
| `RestartJobSet` | Recreates every child Job of the set. | Yes. The default. |
| `RestartJobSetAndIgnoreMaxRestarts` | Recreates every child Job of the set. | No |
| `RestartJob` | Recreates only the Job that failed. | Yes, in a per-Job count that shares the `maxRestarts` budget |
| `RestartJobAndIgnoreMaxRestarts` | Recreates only the Job that failed. | No |

The actions are in the [failure policy docs][jobset-fp] and in the
[API types][jobset-types], lines 463 to 485 for the restart actions. For
`RestartJob` the budget is shared: `restartsCountTowardsMax` plus the sum of
`jobRestartsCountTowardsMax` must stay below `maxRestarts`, and every
replicated job must have 1024 replicas or fewer. Rules are evaluated in
order and the first match runs. A rule can match on `onJobFailureReasons`,
`onJobFailureMessagePatterns` and `targetReplicatedJobs`.

A policy that restarts the whole group and counts each restart looks like
this. It is a fragment of a JobSet, not a manifest to apply:

```yaml
spec:
  failurePolicy:
    maxRestarts: 2
    rules:
      - name: restartGroup
        action: RestartJobSet
```

Rule names must match `^[A-Za-z]([A-Za-z0-9_,:]*[A-Za-z0-9_])?$`. The name
cannot contain a hyphen. The webhook rejected a rule named `one-rank` while
this lab was written.

### The two RestartJob actions need a feature gate

`RestartJob` and `RestartJobAndIgnoreMaxRestarts` are behind the alpha feature
gate `RestartJob`, which defaults to off. While it is off, the webhook refuses
both actions. The failure policy docs do not mention the gate. It is listed in
[`features.go`][jobset-features], with five other alpha gates: `InPlaceRestart`,
`ElasticJobSet`, `ExecutionAttemptsTracking`, `JobSetActiveDeadlineSeconds` and
`JobSetWorkloadAwareSchedulingAPI`.

The chart sets gates through the `controller.featureGates` map. This is the
values file that turns the gate on:

```yaml
controller:
  featureGates:
    RestartJob: true
```

The chart's Deployment has no checksum annotation, so a `helm upgrade` does not
roll the controller. Restart it by hand after the upgrade. Step 9 of the lab
shows the refusal with the gate off, the upgrade and the restart, and the
same probe passing afterwards. Check the gate before you ship a policy with a
`RestartJob` rule. Without it the rule fails at apply time, not later, when a
Pod dies. The gate is set for the whole controller, so every JobSet in the
cluster can use the alpha actions once it is on.

## An eviction is not a failure

A drain, an eviction and a preemption each remove a Pod that did nothing
wrong. If they count as failures, they spend the restart budget on events the
workload did not cause.

Kubernetes records these removals in the Pod condition `DisruptionTarget`,
stable since Kubernetes 1.31, with a reason. The reasons are
`PreemptionByScheduler`, `DeletionByTaintManager`, `EvictionByEvictionAPI`,
`DeletionByPodGC` and `TerminationByKubelet`. A plain `kubectl delete pod`
sets no `DisruptionTarget` condition at all, as the
[disruption docs][disruptions] describe. A drain uses the Eviction API, which
[06.05](../06-production-readiness/05-reliability-and-disruptions.md) covers.
Preemption by the scheduler is in
[04.03](../04-scheduling/03-priority-and-preemption.md). The Job-level
`podFailurePolicy` is in [01.07](../01-core-workloads/07-jobs-and-cronjobs.md).

The fix is a pair of rules, one on each layer. The child Job fails with a
reason when a Pod is disrupted. The JobSet then restarts on that reason,
without spending the budget. These are fragments of a JobSet:

```yaml
spec:
  replicatedJobs:
    - name: rank
      template:
        spec:
          backoffLimit: 0
          podFailurePolicy:
            rules:
              - action: FailJob
                onPodConditions:
                  - type: DisruptionTarget
          template:
            spec:
              restartPolicy: Never
```

```yaml
spec:
  failurePolicy:
    maxRestarts: 1
    rules:
      - name: evictionIsNotAFailure
        action: RestartJobSetAndIgnoreMaxRestarts
        onJobFailureReasons:
          - PodFailurePolicy
```

The Job's condition keeps the reason `PodFailurePolicy` when `FailJob` ends
it, which is what the JobSet rule matches. The
[docs example][podfailure-example] uses the same reason match. A
`podFailurePolicy` needs `restartPolicy: Never`
on the Pod template, and rules are evaluated in order
([Job docs][jobdocs]).

Each layer counts something different. The Job layer turns a disrupted Pod
into a failed Job and counts it against nothing, because the Job's
`backoffLimit` is already 0. The JobSet layer keeps two counters.
`restarts` counts every restart. `restartsCountTowardsMax` counts only the
ones that spend the budget. Drill 3 reads both after two evictions and a plain
delete.

## TrainJob against PyTorchJob, field by field

Two APIs give you a multi-node PyTorch run, and they differ in shape. The
legacy `PyTorchJob` comes from the Training Operator, in `kubeflow.org`.
[12.04](04-distributed-training.md) pins v1.9.4, published on 2026-08-18, and
reads its manifests.
The `TrainJob` comes from Kubeflow Trainer v2, in
`trainer.kubeflow.org/v1alpha1`. The latest stable release is v2.4.0,
published on 2026-11-06, and the [README][trainer-readme] says the project is
in alpha and its APIs may change.

A reader in 2026 meets both. `PyTorchJob` stays in manifests written for the
Training Operator, and 12.04 shows it as not run. `TrainJob` is where Trainer
v2 puts its work. Existing clusters and manifests run `PyTorchJob`, on
Training Operator v1.9.x, whose source the [README][trainer-readme] says the
community maintains only on the `release-1.9` branch. New work targets
`TrainJob`, which is alpha, so pin the Trainer version and re-read the types
before each upgrade. The [migration guide][migration] says v2 introduces new
APIs that replace the older framework-specific CRDs, and it states no
maturity level, so the README's alpha label is the one to weigh. Kueue
integrates TrainJob from Trainer v2.0.0 on ([Kueue docs][kueue-trainjob]),
which is what drill 7 uses.

| Concern | PyTorchJob (Training Operator v1.9.4) | TrainJob (Trainer v2.4.0) |
|---|---|---|
| Shape | `spec.pytorchReplicaSpecs` with `Master` and `Worker` | `spec.trainer`, one section for the run |
| Runtime | None | `runtimeRef` to a TrainingRuntime or ClusterTrainingRuntime |
| Nodes | Replica counts per role | `trainer.numNodes` |
| Processes per node | `nprocPerNode` | `trainer.numProcPerNode` |
| Image and command | In the replica's pod template | `trainer.image`, `trainer.command`, `trainer.args` |
| Environment | In the replica's pod template | `trainer.env`, where the `PET_` names are reserved |
| Elastic | `elasticPolicy` | None. See the elastic section. |
| Retries | `runPolicy.backoffLimit` | None. Set in the runtime template. |
| Deadline | `runPolicy.activeDeadlineSeconds` | `activeDeadlineSeconds` |
| Suspend | `runPolicy.suspend` | `suspend` |
| Patches | None | `runtimePatches`, which patch the runtime's template |

The field references are in the [TrainJob types][trainjob-types] at v2.4.0 and
the [PyTorchJob types][pytorchjob-types] at v1.9.4. The migration guide maps
`Master` plus one `Worker` to `numNodes: 2`, and the image and command to
`trainer.image` and `trainer.command`.

The TrainJob has no `failurePolicy`, no `backoffLimit` and no per-rank shape.
Those live in the runtime. A TrainingRuntime carries a `template` that is a
full JobSet spec, and its `failurePolicy` is copied into the JobSet that the
TrainJob creates. `runtimePatches` can patch the runtime's metadata, volumes,
containers, scheduling fields and `terminationGracePeriodSeconds`, and it
cannot add a failure policy. Step 10 of the lab installs Trainer 2.4.0 on the
JobSet from step 9, applies a TrainingRuntime called `torch-cpu` and runs a
TrainJob called `first`. The JobSet it creates carries the runtime's policy,
and its one replicated job is an Indexed Job with two Pods and
`backoffLimit: 0`:

<!-- gate: output -->

```text
{"maxRestarts":2,"restartStrategy":"Recreate"}
2 pods in one Indexed Job, backoffLimit 0
```

The block above is quoted from step 10 and shown in full there. To change the
policy, change the runtime template. Every TrainJob that uses the runtime then
gets the same policy.

This is the part of the lab's TrainingRuntime that carries it. It is a
fragment of what `12-21.sh` generates, not a manifest to apply, and it leaves
out the Pod spec:

```yaml
spec:
  template:
    spec:
      failurePolicy:
        maxRestarts: 2
      replicatedJobs:
        - name: node
          template:
            metadata:
              labels:
                trainer.kubeflow.org/trainjob-ancestor-step: trainer
            spec:
              backoffLimit: 0
```

Trainer also injects the environment that `torchrun` reads: `PET_NNODES`,
`PET_NPROC_PER_NODE`, `PET_NODE_RANK`, `PET_MASTER_ADDR` and `PET_MASTER_PORT`.
Training code does not set these, and Trainer refuses them in `trainer.env`.
`trainer.image` replaces the image of the runtime's trainer container, which
is named `node` in the runtime this lab uses.

## Elastic training under a TrainJob

A TrainJob has no range of nodes. `numNodes` is one number. The source keeps a
TODO at line 276 of [`trainjob_types.go`][trainjob-types], which asks whether
TrainJob should support a dynamic node count for PyTorch elastic, as in
`--nnodes=1:4`.

The reason is the shape of the run. A TrainJob is one Indexed Job, so every
rank is a completion of the same Job. A `RestartJob` rule recreates a whole
child Job, which on a TrainJob means every rank. Elastic runs here use a plain
JobSet with one child Job per rank, so a restart touches only that rank's Job.
Step 15 of the lab does that, with `torchrun` in c10d mode and `--nnodes=1:2`.
Its only rule is `RestartJob` on the rank Jobs, which is why the
feature gate above matters:

```yaml
spec:
  failurePolicy:
    rules:
      - name: oneRank
        action: RestartJob
        targetReplicatedJobs: [rank]
```

Under the default `RestartJobSet` the survivor is killed along with the failed
rank, and elastic behaviour never shows: drill 1 shows both ranks recreated
after one delete. There is a second shape that can work, and the chapter does
not run it: one Indexed Job with `completions: 2`, a `backoffLimit` above 0
and a `podFailurePolicy`. The Job controller then replaces the failed Pod
inside the same Job, and no JobSet rule fires. A TrainJob has no field for a
node range: `numNodes` is one number, as the TODO above says. Whether a
`--nnodes=1:2` flag in `trainer.command` can override the injected
`PET_NNODES` was not tried.

Two `torchrun` facts matter. The default rendezvous backend is `static`, so
c10d has to be chosen with `--rdzv-backend`. In the elastic agent, a failed
worker group spends one of `--max-restarts`, and a membership change does not.
The [agent source][torch-api] and the [elastic docs][torch-elastic] cover
both. Drill 4 runs the shape and reports what the survivor and the
replacement did when rank 1 was lost and when rank 0 was lost.

Two decisions follow from this section. The restart policy of a TrainJob is
set in the runtime template, not on the TrainJob. Elastic membership is a
JobSet pattern with one child Job per rank, not a TrainJob field. Make both
choices before the first node fails. What the other ranks' collectives do
while a rank is gone is the subject of
[12.22](22-collectives-parallelism-and-the-gpu-fabric.md).

## Hands-on: a training run that is killed on purpose

**Run it with its script.** The blocks below show what
[labs/12-21.sh](../examples/security-lab/labs/12-21.sh) runs, so do not paste
them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/12-21.sh`.

The lab builds a small training job and then gives it the failures a real run
has to survive. It is one script, `12-21.sh`, in two parts. Part A is the
checkpoint arithmetic and needs no cluster. Part B creates a kind cluster of
its own, installs the three operators, and runs the drills. The steps below
follow the lab in order, and every command and output block is copied from
the [lab transcript](../examples/security-lab/evidence/12-21.txt). The
shell variables in the commands, such as `$NS`, `$IMG` and `$TRNS`, are set by
the script, as are the helpers `js_status`, `pod_of`, `tj0` and `wl`. Every
captured block comes from the CPU stand-in described at the top of the chapter.

Run the script only against a machine you own. It refuses to run if a kind
cluster of its name exists or if the Docker engine is remote, and it deletes
its own cluster, image and work directory when it ends. Four failures are
labelled deliberate in the transcript: the refused rule of step 9, the third
kill of step 12, the second plain delete of step 14 and the loss of rank 0 in
step 15. The hung rank of step 16 and the 2 s grace period of step 17 also
fail on purpose, and the transcript does not label them.

### Lab header

- **Tier:** A. Nothing reaches a cloud account, and nothing runs on a GPU.
- **Cluster:** a kind cluster of its own, `p12-21-train`, with one
  control-plane node and one worker. The lab's cluster setting is `none`: the
  script makes the cluster itself. etcd runs with `unsafe-no-fsync` set. That
  makes etcd faster, and it gives up the durability that a real control plane
  needs. The cluster is disposable: delete it when the lab ends, and never put
  anything in it that you need to keep.
- **Versions:**
  - kind v0.33.0, with the node image at Kubernetes v1.37.0
  - kubectl v1.37.2
  - Helm v3.22.1
  - JobSet 0.13.1
  - Kubeflow Trainer 2.4.0
  - Kueue 0.21.1
  - torch 2.15.0+cpu and numpy 2.5.5
- **Kueue pin:** Kueue 0.21.2 was released on 2026-12-17 as a bug-fix patch.
  The lab pins 0.21.1, the version the other Part 12 labs pin. The
  [0.21.2 release notes][kueue-021-2] list several preemption fixes, and the
  chapter was not run against that patch.
- **Recorded on:** a GitHub Actions runner (Ubuntu 26.04.1, 4 vCPU, about
  16 GiB of memory). The run is [50897762717][run], the third recording. The
  script header says about 15 minutes on a 4 vCPU runner, and the runner job
  took about 17 minutes from its start to its end.
- **Measured on that run:**
  - Pod working set with Kueue, Trainer, JobSet and both ranks running:
    1,019 MiB in total. The two rank Pods were at 444 and 460 MiB, Kueue at
    61 MiB, Trainer at 32 MiB and JobSet at 22 MiB. The totals are in
    [The footprint](#the-footprint).
  - Peak resident memory of one rank process in the first TrainJob: 391 MiB.
  - `docker stats` reported 1.084 GiB for the control-plane node container and
    1.278 GiB for the worker, 2.36 GiB together.
  - Memory pressure, the `some` line of the kernel's pressure stall
    information, averaged 0.00 over ten seconds.
- **Pins and checks:**
  - Every tool is downloaded at a pinned release and checked against its
    SHA-256, and a file that does not match stops the run.
  - The three Helm charts are checked against a pinned SHA-256 the same way.
  - Every operator image is pinned by digest.
  - Every namespace is labelled `restricted`.
  - Every workload carries the baseline from
    [01.01](../01-core-workloads/01-pods.md#baseline).
- **What did not work the first time:** this is the third recording of the
  lab. The problems of the first two, and of the cluster behind them, are
  listed in the last section of this part.

Step 1 downloads the tools and checks them. Its output is the first check
that the pins match:

```bash
kind version; kubectl version --client | head -1; helm version --short
```

<!-- gate: output -->

```text
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
v3.22.1+gd6c1a0e
```

<!-- gate: output -->

```text
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
helm v3.22.1: sha256 896cf63684a42a72... matches the pin and the published file
JobSet chart 0.13.1: sha256 976eeb2963e32f99... matches the pin only
Kueue chart 0.21.1: sha256 10041fa9d285d08f... matches the pin only
Trainer chart 2.4.0: sha256 b3aabe73ed562499... matches the pin
```

The first three lines are the tools, checked against the checksum file each
project publishes. The next three are the charts. JobSet and Kueue publish no
checksum file for their chart, so those two lines say "matches the pin only",
and the Trainer chart is checked against the layer digest its registry
publishes.

### Part A: the calculators

Part A is steps 2 to 5 of the lab: the two calculators and their tests, the
size and write time of a 70 billion parameter checkpoint on one gp3 volume,
the Young and Daly interval and its effect on training goodput, and the
Llama 3 figures with a spare pool for 64 nodes. Their output is quoted in
[The arithmetic of a checkpoint](#the-arithmetic-of-a-checkpoint) and is not
repeated here. The interval calculator uses the compute-interval form,
`sqrt(2 C M)`, which leaves the checkpoint time out of the interval. Keep that
in mind when you compare its numbers with the formulas in the papers.

### Part B: a cluster of its own, three operators and an image

Part B is steps 6 to 21. From here the chapter is script-only for manifests:
it shows each step's commands and captured output, and the manifests and values
files that the steps apply are generated by the lab script,
[`12-21.sh`](../examples/security-lab/labs/12-21.sh). They are long and
repeat the same Pod spec, so the chapter does not copy them. Every workload in
them carries the baseline: `restricted` namespaces, `runAsNonRoot` with user
and group 65532, `RuntimeDefault` seccomp, no privilege escalation, a read-only
root filesystem with an `emptyDir` at `/tmp`, all capabilities dropped,
resource requests and a memory limit, and `automountServiceAccountToken:
false`. The one exception is the probe JobSet of step 9, which is only ever
sent as a server-side dry run and creates nothing. The YAML fragments in the
sections above have no `kind:` and are not applied. The checkpoint volume is
the one writable path beside `/tmp`. Each operator is installed into its own
`restricted` namespace, and the charts' default security contexts passed
without an exception: the three controller Pods were admitted and ran, as the
outputs of steps 9, 10 and 18 show. The values files set only the image
digests, the `RestartJob` gate, Trainer's `jobset.install: false` and, for
Kueue, a replacement manager config with three integrations.

**Step 6: the cluster.** The lab creates one control-plane node and one
worker. Both ranks run on the worker, so the one local-path volume, which is
`ReadWriteOnce`, holds the checkpoint directory they share. A real cluster
needs a `ReadWriteMany` volume or object storage for that. Pod Security
`restricted` is the cluster default, as in
[00.07](../00-foundations/07-local-cluster-setup.md), so a namespace with no
label still gets it. etcd runs with `unsafe-no-fsync`, as described in the
header.

<!-- gate: output -->

```text
kubectl context: kind-p12-21-train
the cluster was ready after 48 seconds
```

```bash
kubectl get nodes
```

<!-- gate: output -->

```text
NAME                         STATUS   ROLES           AGE   VERSION
p12-21-train-control-plane   Ready    control-plane   27s   v1.37.0
p12-21-train-worker          Ready    <none>          13s   v1.37.0
```

**Step 7: the namespaces, the network policy and the volume.** Four
namespaces are created, one each for the training ranks, JobSet, Trainer
and Kueue. Each one is labelled `restricted` for enforce. The ranks get a
default-deny NetworkPolicy and an allow rule for the training group. The
checkpoint volume is a PersistentVolumeClaim, `p12-21-ckpt`.

```bash
kubectl apply -f netpol.yaml
kubectl get ns "$NS" "$JSNS" "$TRNS" "$KQNS" -L pod-security.kubernetes.io/enforce
kubectl get storageclass
```

<!-- gate: output -->

```text
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-training-group created
persistentvolumeclaim/p12-21-ckpt created
```

<!-- gate: output -->

```text
NAME             STATUS   AGE   ENFORCE
p12-21-train     Active   0s    restricted
p12-21-jobset    Active   0s    restricted
p12-21-trainer   Active   0s    restricted
p12-21-kueue     Active   0s    restricted
```

<!-- gate: output -->

```text
NAME                 PROVISIONER             RECLAIMPOLICY   VOLUMEBINDINGMODE      ALLOWVOLUMEEXPANSION   AGE
standard (default)   rancher.io/local-path   Delete          WaitForFirstConsumer   false                  23s
```

The default storage class is `standard`, backed by `rancher.io/local-path`.
Its binding mode is `WaitForFirstConsumer`, so the claim binds when the
first Pod that uses it is scheduled. The volume is local to one node. It
is good enough for the lab, and it is not a storage tier that a real run
should rely on.

**Step 8: the training image.** The image is built from the digest-pinned
base and the hash-pinned wheels of
[12.12](12-gpu-fleet-operations.md), plus numpy. The build output shows
the torch and numpy versions and that the program can use the `gloo`
backend. Then the image is loaded into the kind worker.

```bash
docker build --progress=plain -t "$IMG" img 2>&1 | grep -E 'torch 2\.|ERROR' | sed 's/^#[0-9]* [0-9.]* //'
docker image inspect "$IMG" --format '{{.Size}} bytes'
kind load docker-image "$IMG" --name "$CLUSTER" --nodes "$W" >/dev/null 2>&1; echo "kind load exit=$?"
```

<!-- gate: output -->

```text
torch 2.15.0+cpu numpy 2.5.5 gloo True
323396938 bytes
kind load exit=0
```

The image was built and loaded in 94 seconds. The numpy package is there
for one reason. DCP's `gather_object` calls
`Tensor.numpy()`, and without numpy the first save fails with
`RuntimeError: Numpy is not available`. The lab reproduced that failure
before it added numpy to the image.

**Step 9: JobSet, and a restart rule that is refused on purpose.** The
lab installs JobSet 0.13.1 with Helm and checks that the controller runs
from the pinned image digest.

```bash
helm install jobset "jobset-$JOBSET_V.tgz" -n "$JSNS" --wait -f jobset-values.yaml 2>&1 | grep -E '^(NAME|NAMESPACE|STATUS)'
kubectl -n "$JSNS" get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image
```

<!-- gate: output -->

```text
NAME: jobset
NAMESPACE: p12-21-jobset
STATUS: deployed
NAME                                 READY   IMAGE
jobset-controller-646d669d45-79pd7   true    registry.k8s.io/jobset/jobset:v0.13.1@sha256:f4cb85f3261bb141b94535e42a070f370459c6cd8ec07924705708bf7ca552aa
```

Next the lab sends a JobSet with a `RestartJob` failure policy to the
server, while the feature gate for that action is still off. The
server refuses it. This refusal is deliberate. It shows the gate that
the rest of the lab depends on.

```bash
kubectl apply --dry-run=server -f probe-restartjob.yaml 2>&1 | cut -c1-230
```

<!-- gate: output -->

```text
The JobSet "probe" is invalid: <nil>: Internal error: RestartJob and RestartJobAndIgnoreMaxRestarts failure policy actions are not allowed when RestartJob feature gate is disabled
```

The `RestartJob` action restarts only the Job that failed, and it is an
alpha feature. The webhook refuses it until the `RestartJob` gate is on.
The gate is set through the chart value `controller.featureGates`, which
the chart writes into the controller's ConfigMap. The Deployment does not
restart on a config change, so the lab upgrades the release and then
restarts the Deployment by hand.

```bash
helm upgrade jobset "jobset-$JOBSET_V.tgz" -n "$JSNS" --wait -f jobset-values.yaml 2>&1 | grep -E '^(STATUS|REVISION)'
kubectl -n "$JSNS" rollout restart deploy 2>&1; kubectl -n "$JSNS" rollout status deploy --timeout=120s
kubectl -n "$JSNS" get configmap -o jsonpath='{.items[0].data.controller_manager_config\.yaml}' | grep -A2 featureGates
```

<!-- gate: output -->

```text
STATUS: deployed
REVISION: 2
deployment.apps/jobset-controller restarted
Waiting for deployment "jobset-controller" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "jobset-controller" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "jobset-controller" rollout to finish: 1 old replicas are pending termination...
deployment "jobset-controller" successfully rolled out
featureGates:
  RestartJob: true
```

The same probe now passes the server's checks:

```bash
kubectl apply --dry-run=server -f probe-restartjob.yaml 2>&1 | cut -c1-200
```

<!-- gate: output -->

```text
jobset.jobset.x-k8s.io/probe created (server dry run)
```

The gate is set for the whole controller, so every JobSet in the cluster
can now use `RestartJob`. Nothing in this section uses it yet. The lab
turns it on here so that the later steps can apply their restart rules.

**Step 10: Kubeflow Trainer, and a TrainJob that uses the image.** The
lab installs Trainer 2.4.0 with `jobset.install` set to `false`. The
chart's value defaults to `true`, and with that default the chart installs
a second JobSet. The lab uses the JobSet from step 9 instead. The Trainer
chart comes from the OCI registry, and its controller runs from a pinned
digest.

```bash
helm install kubeflow-trainer "kubeflow-trainer-$TRAINER_V.tgz" -n "$TRNS" --wait --timeout 5m -f trainer-values.yaml 2>&1 | grep -E '^(NAME|NAMESPACE|STATUS)'
kubectl -n "$TRNS" get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image
kubectl get crd -o name | grep -E 'trainer.kubeflow.org|jobset'
```

<!-- gate: output -->

```text
NAME: kubeflow-trainer
NAMESPACE: p12-21-trainer
STATUS: deployed
NAME                                                  READY   IMAGE
kubeflow-trainer-controller-manager-6c888bdc9-fbvhq   true    ghcr.io/kubeflow/trainer/trainer-controller-manager:v2.4.0@sha256:2bb1f9675207119ae59850db40325b7078a5edeb19db1d90d1cb8eba20522bc7
customresourcedefinition.apiextensions.k8s.io/clustertrainingruntimes.trainer.kubeflow.org
customresourcedefinition.apiextensions.k8s.io/jobsets.jobset.x-k8s.io
customresourcedefinition.apiextensions.k8s.io/optimizationjobs.trainer.kubeflow.org
customresourcedefinition.apiextensions.k8s.io/trainingruntimes.trainer.kubeflow.org
customresourcedefinition.apiextensions.k8s.io/trainjobs.trainer.kubeflow.org
```

The lab applies a `TrainingRuntime` named `torch-cpu` and then a
`TrainJob` named `first`. The TrainJob sets `trainer.image`, which
replaces the image of the runtime's trainer container. That is how the
TrainJob runs `p12-21/train:dev` and not the runtime's default image.

```bash
kubectl apply -f runtime.yaml
```

<!-- gate: output -->

```text
trainingruntime.trainer.kubeflow.org/torch-cpu created
trainjob.trainer.kubeflow.org/first created
```

The lab then reads the TrainJob's conditions, the JobSet under it, the
Pods and the environment that Trainer gave one rank. `tj0` is a helper
that the script defines, and the commands use it to pick a rank Pod.

```bash
kubectl -n "$NS" get trainjob first -o jsonpath='{range .status.conditions[*]}{.type}={.status} ({.reason}){"\n"}{end}'
kubectl -n "$NS" get jobset first -o jsonpath='{.spec.failurePolicy}{"\n"}{.spec.replicatedJobs[0].template.spec.parallelism}{" pods in one Indexed Job, backoffLimit "}{.spec.replicatedJobs[0].template.spec.backoffLimit}{"\n"}'
kubectl -n "$NS" get pods -l jobset.sigs.k8s.io/jobset-name=first -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,IMAGE:.spec.containers[0].image
kubectl -n "$NS" get pod "$(tj0 first)" -o json | jq -r '.spec.containers[0].env[] | select(.name | startswith("PET_")) | "\(.name)=\(.value // .valueFrom.fieldRef.fieldPath)"'
kubectl -n "$NS" logs "$(tj0 first)" | grep -E 'start|ckpt|done|peak_rss' | sed 's/^t=[0-9.]* //'
```

<!-- gate: output -->

```text
Complete=True (AllJobsCompleted)
```

<!-- gate: output -->

```text
{"maxRestarts":2,"restartStrategy":"Recreate"}
2 pods in one Indexed Job, backoffLimit 0
```

<!-- gate: output -->

```text
NAME                   PHASE       IMAGE
first-node-0-0-9ggh4   Succeeded   p12-21/train:dev
first-node-0-1-8vsmc   Succeeded   p12-21/train:dev
```

<!-- gate: output -->

```text
PET_NNODES=2
PET_NPROC_PER_NODE=1
PET_NODE_RANK=metadata.annotations['batch.kubernetes.io/job-completion-index']
PET_MASTER_ADDR=first-node-0-0.first
PET_MASTER_PORT=29500
```

<!-- gate: output -->

```text
world=2 start step=0 (no checkpoint)
world=2 ckpt step-000020 mode=sync blocked_s=0.18 wsum=-368.710633
world=2 ckpt step-000040 mode=sync blocked_s=0.23 wsum=-87.987362
world=2 done step=40
rank=0 peak_rss_mib=391
```

The TrainJob completed. Trainer set the `PET_*` variables on each rank.
`PET_NODE_RANK` comes from the Job's completion index, and
`PET_MASTER_ADDR` is the hostname of the first rank under the JobSet's
headless Service. Trainer owns these names, so `trainer.env` refuses them.

The TrainJob creates one Indexed Job with two Pods. Its shape has one
replicated Job, so the TrainJob API cannot give one rank a restart rule
of its own. That is why the later restart steps use a JobSet directly.

#### What the image and the volume are for

Three artifacts from Part B are reused by the steps that follow. The names of
the image and the volume are fixed here, once, so that a lab that builds on
this one can refer to them.

- **The image, `p12-21/train:dev`.** It is 323,396,938 bytes. It has the
  12.12 recipe, the hash-pinned wheels and numpy 2.5.5. The TrainJob runs
  it through `trainer.image`, and the ranks of the later steps run it
  directly.
- **The volume, `p12-21-ckpt`.** It is a PersistentVolumeClaim from the
  `standard` storage class, mounted at `/ckpt` in the rank Pods. The
  checkpoints that survive a restart live there, so it has to outlive a
  Pod. It is not a replica, and a node loss takes it with the node.
- **The program,
  [`train.py`](../examples/bookstore/ml/dcp-train/train.py).** It is a
  small training run written with FSDP2 `fully_shard`. Each checkpoint is
  written with the Distributed Checkpoint (DCP) save. The save follows a
  commit protocol: the checkpoint is written to a `step-N.partial`
  directory and renamed to `step-N` only when it is complete, and a
  `latest` marker is updated after that. With `--sigterm-save`, the program
  reads a SIGTERM flag, and the ranks all-reduce that flag at every step, so
  that they agree on when to stop. Its checkpoint writer is throttled, which
  is how the lab stands in for a slow storage tier.

FSDP2 runs on the CPU here, with the gloo backend, in the CPU build of
torch 2.15.0. Its state dict holds DTensor shards, and DCP saves those
shards directly. The lab also restores a checkpoint with a different rank
count: from two ranks to one in step 13, and from one rank back to two in
drill 4.

A rename can fail. If a rank is killed between the rename of
`step-N.partial` and the update of `latest`, and the run later resumes
from an older step and saves again, the rename of `step-N.partial` to
`step-N` fails with `Directory not empty`, because `step-N` already
exists. The lab removes the old directory before it renames. Keep that
case in mind for the sections that kill ranks.

#### Checkpoint cost: synchronous against asynchronous

Step 11 measures what a save costs the training loop. It is a loop over two
JobSets that differ only in `--mode`, with 10 steps between saves. The state
is 75 MiB. The writer is throttled to 20 MiB/s, which is a stand-in for a slow
storage tier and not a measurement of any real storage. The lab runs the same
40 steps twice, first with synchronous saves and then with asynchronous saves.

<!-- gate: output -->

```text
mode=sync
ckpt step-000010 mode=sync blocked_s=3.61 wsum=-6147.669981
ckpt step-000020 mode=sync blocked_s=3.61 wsum=-7038.685648
ckpt step-000030 mode=sync blocked_s=3.62 wsum=-7324.134428
ckpt step-000040 mode=sync blocked_s=3.62 wsum=-7010.522376
0.564 s per step over 42 steps, saves included
mode=async
ckpt step-000010 mode=async blocked_s=0.05 wsum=-6147.669981
ckpt-done step-000010 total_s=3.61
ckpt step-000020 mode=async blocked_s=0.03 wsum=-7038.685648
ckpt-done step-000020 total_s=3.61
ckpt step-000030 mode=async blocked_s=0.02 wsum=-7324.134428
ckpt-done step-000030 total_s=3.62
ckpt step-000040 mode=async blocked_s=0.03 wsum=-7010.522376
ckpt-done step-000040 total_s=3.62
0.411 s per step over 42 steps, saves included
```

The per-step figure is the time from the `start` line to the `done` line,
divided by the 41 gaps between the 42 log lines that carry `step=`. The label
"over 42 steps" in the transcript counts those 42 lines, the `start` and
`done` lines included, and not the 40 training steps.

Read the `blocked_s` column first. With synchronous saves, the training
loop waits for each save to finish. Every save blocks for 3.61 to 3.62
seconds, and the run averages 0.564 seconds per step, saves included.

With asynchronous saves, the loop waits only for the staging of the state
before it goes on. The blocked time is 0.02 to 0.05 seconds. The write
itself still takes the same time. The `ckpt-done` lines report a
`total_s` of 3.61 to 3.62 seconds for the background write.
The run averages 0.411 seconds per step, saves included.

The per-step average falls by much less than the blocked time. The program
finishes a pending save before it starts the next one, and the saves are ten
steps apart, which is about 2 seconds of steps (the sync run's 0.564 seconds
per step, less what its saves add). That is less than one write of 3.6
seconds, so part of each write is waited for at the next save. `train.py`
makes that wait before it starts the timer, so `blocked_s` in the async run
is the staging cost only and leaves the wait out. The measured gain is the
change in the per-step average: 0.153 seconds over 41 intervals is about
6.3 seconds, or about 1.6 seconds for each of the 4 saves. The blocked time
removed per save is about 3.6 seconds. Use the per-step average to say what
asynchronous saves bought, and `blocked_s` only for what staging costs. The
lab does not log the wait on the previous write.

An asynchronous save also commits late. The rename and the update of
`latest` happen when the next save, or the end of the run, finishes the
pending write. In this lab a rank that fails during a write, or before the
next save, leaves `latest` naming a checkpoint that is up to one interval
older than the last save started.

**Do not read this as "async is cheap".** On a GPU, the main cost of
`async_save` is the device-to-host copy that stages the state, and a CPU run
has no such copy to make: its tensors are already in host memory. The 0.02 to
0.05 seconds above therefore understate what a GPU run pays, and this lab
cannot say by how much. Measure it on the hardware you train on.

The asynchronous path is also not yet a stable API. The `async_save` function
stages the state dict to CPU memory by default, calls the save in a separate
thread, and returns a Future. The default checkpointer type is `THREAD`. The
function's own documentation says "This feature is experimental and subject
to change" ([`state_dict_saver.py` at v2.15.0][state-dict-saver]). A
checkpoint is usable only when its write has finished, so code that depends on
one should wait on the Future and not assume the save is done. The drills that
follow use synchronous saves.

Three things to take from this measurement:

- The gain is smaller than the blocked time removed: about 1.6 seconds per
  save here, against 3.6 seconds. The write still takes about 3.6 seconds,
  and it still has to finish before a checkpoint can be used.
- The throttle sets the write time. On real storage the numbers change,
  and the lab does not measure real storage.
- Asynchronous saves keep a copy of the state in CPU memory while the
  write runs, because staging is the default.

#### Drill 1: a group restart, and the restart budget

This is step 12. The drill runs a group of two ranks as one JobSet. Each rank
is its own child Job with one Pod, and both Jobs have `backoffLimit: 0`. The
JobSet has no failure policy rules and `maxRestarts` set to 2. With no rule to
match, the JobSet uses its default action, which is `RestartJobSet`. That
action counts against `maxRestarts`
([failure policy page][jobset-fp]). Both Jobs have `backoffLimit: 0` for the
reason given in the first section on restarts: with a higher limit, the Job
controller would replace the Pod and the JobSet policy would never fire.

Check the policy first:

```bash
kubectl -n "$NS" get jobset grp -o jsonpath='{.spec.failurePolicy}{"\n"}'
js_status grp
```

<!-- gate: output -->

```text
{"maxRestarts":2,"restartStrategy":"Recreate"}
{"restarts":0,"restartsCountTowardsMax":null,"jobRestarts":[{"rj":"rank","restarts":null,"countTowardsMax":null}],"conditions":[]}
```

The restart counters start at zero. `js_status` is the lab's helper. It prints
`.status.restarts`, `.status.restartsCountTowardsMax`, the per-Job restart
lists and the true conditions of the JobSet.

Now delete the rank 1 Pod with a plain delete, not an eviction. The first
kill and the second kill produce this output:

<!-- gate: output -->

```text
--- kill 1: the rank 1 Pod is deleted (a plain delete, not an eviction)
world=2 resumed step=30 saved_world=2 from=step-000030 load_s=0.12 wsum=-302.252152
the old rank 0 logged step 30 last; the new one resumed at step 30: 0 steps lost; 7 s from the kill to the first new step
Pod UIDs before: 9ecce174 45b9b3b2
Pod UIDs after:  7ba76464 9ab971a4 (both ranks are new: the survivor was recreated too)
{"restarts":1,"restartsCountTowardsMax":1,"jobRestarts":[{"rj":"rank","restarts":null,"countTowardsMax":null}],"conditions":[]}
--- kill 2: the rank 1 Pod is deleted (a plain delete, not an eviction)
world=2 resumed step=40 saved_world=2 from=step-000040 load_s=0.12 wsum=-87.987362
the old rank 0 logged step 49 last; the new one resumed at step 40: 9 steps lost; 6 s from the kill to the first new step
Pod UIDs before: 7ba76464 9ab971a4
Pod UIDs after:  a564ea35 49d90efe (both ranks are new: the survivor was recreated too)
{"restarts":2,"restartsCountTowardsMax":2,"jobRestarts":[{"rj":"rank","restarts":null,"countTowardsMax":null}],"conditions":[]}
```

Four things in that output matter.

**A plain delete is a failure, and a kill recreates both ranks.** A plain
`kubectl delete pod` failed the child Job against its `backoffLimit: 0`, and
the default `RestartJobSet` recreated the child Jobs, not only the one that
failed. The survivor is not left running: both Pod UIDs change on every kill,
so both ranks start again from the last checkpoint. This is also why the
elastic drill below cannot run on this shape. Under the default, the survivor
is killed along with the failed rank, and torchrun's elastic behaviour never
shows.

**Steps lost is what ran since the last save.** The old rank 0 logged step 49
before the second kill, and the new run resumed at step 40. That is 9 steps
lost. The first kill cost nothing, because the old rank had just logged the
save at step 30. The lab saves every ten steps, so a kill costs between 0 and
9 steps, depending on where it lands. The seven and six second gaps are the
time from the kill to the first step of the new run.

**The budget is spent one restart at a time.** After the first kill,
`restarts` and `restartsCountTowardsMax` are both 1. After the second they are
both 2.

**The third failure is deliberate, and it ends the run.** It goes past
`maxRestarts`, and the JobSet ends in `Failed/ReachedMaxRestarts`. Step 12
reads the final counters and then the events of the JobSet and of the Jobs:

```bash
js_status grp
kubectl -n "$NS" get events --field-selector involvedObject.kind=JobSet,involvedObject.name=grp -o custom-columns=REASON:.reason,MESSAGE:.message | cut -c1-150
kubectl -n "$NS" get events --field-selector involvedObject.kind=Job -o custom-columns=REASON:.reason,MESSAGE:.message | sort | uniq -c
```

<!-- gate: output -->

```text
{"restarts":2,"restartsCountTowardsMax":2,"jobRestarts":[{"rj":"rank","restarts":null,"countTowardsMax":null}],"conditions":["Failed/ReachedMaxRestarts"]}
```

<!-- gate: output -->

```text
REASON                             MESSAGE
DefaultFailurePolicy               applying RestartJobSet failure policy action (first failed job: grp-rank-1)
RestartJobSetFailurePolicyAction   applying RestartJobSet failure policy action (first failed job: grp-rank-1)
JobsReady                          all jobs are ready
DefaultFailurePolicy               applying RestartJobSet failure policy action (first failed job: grp-rank-1)
RestartJobSetFailurePolicyAction   applying RestartJobSet failure policy action (first failed job: grp-rank-1)
JobsReady                          all jobs are ready
ReachedMaxRestarts                 jobset failed due to reaching max number of restarts (first failed job: grp-rank-1)
JobSetFailed                       jobset failed
```

The JobSet's events come from `kubectl get events` filtered to the JobSet.
The Job events come from the same command filtered to every Job in the
namespace, counted with `uniq -c`, so they include the Jobs of the earlier
steps, which is why `Completed` and the Pods of other runs appear. The child
Jobs show `BackoffLimitExceeded` three times, one for each of the three kills.
The lines between the first and last Pod are cut here:

<!-- gate: output -->

```text
      3 BackoffLimitExceeded   Job has reached the specified backoff limit
      5 Completed              Job completed
      1 REASON                 MESSAGE
# ...
      1 SuccessfulCreate       Created pod: sync-rank-1-0-76j8s
```

Read the events by name when you debug a run like this. `DefaultFailurePolicy`
and `RestartJobSetFailurePolicyAction` each say that the default action ran.
`BackoffLimitExceeded` is the child Job's message that its backoff limit of 0
was reached. The `ReachedMaxRestarts` event is the one that ends the run.

The lab's `maxRestarts` is the whole group's budget, not a budget per rank.
Every kill of either rank spends it. If you need a kill of one rank to leave
the other running, you need a rank-level rule. That is the `RestartJob` action,
and in JobSet v0.13.1 it is behind the alpha feature gate `RestartJob`, off by
default. Drill 3 uses a rule that restarts the whole set without spending the
budget, and drill 4 uses `RestartJob`. The [failure policy types][jobset-types]
list every action.

#### Drill 2: restore on one rank what two ranks saved

This is step 13. Drill 1 left a checkpoint from a two-rank run. This drill
restores that checkpoint on one rank. The saved world size is 2, and the new
world size is 1. The point is that the restore works at all: a checkpoint
written by two ranks can be loaded by one.

The restore is a single rank that reads the step-60 checkpoint:

```bash
kubectl -n "$NS" logs "$(pod_of restore1 0)" | grep -E 'resumed|done' | sed 's/^t=[0-9.]* //'
```

<!-- gate: output -->

```text
world=1 resumed step=60 saved_world=2 from=step-000060 load_s=0.13 wsum=414.693626
world=1 done step=60
```

The log line says `saved_world=2`, so the checkpoint was written by two
ranks, and `world=1` says the restore ran on one. `wsum` is a checksum of the
full weights: the sum of every parameter, all-gathered across the ranks. It is
the number to compare.

The check is to compare the two sides. The two-rank run logged the same step
with the same `wsum`, and the lab prints the comparison:

<!-- gate: output -->

```text
the 2-rank run logged for step-000060: wsum=414.693626; the 1-rank restore read: wsum=414.693626
check: the weights restored at world size 1 equal the weights saved at world size 2: ok
```

Both sides read `414.693626`. That is the check that matters: a restore that
loads without error but produces different weights would show a different
number here.

This works because of load-time resharding in PyTorch Distributed Checkpoint
(DCP). The DCP documentation says it "handles load-time resharding which
enables saving in one cluster topology and loading into another". The save
step writes each rank's local shards. The load step reads only the data that
the new layout needs. See the [DCP documentation][dcp]. The training program
is written with FSDP2 `fully_shard`, which runs on CPU with gloo in torch
2.15.0+cpu: its state dict holds DTensor shards, and DCP saves those shards
directly.

The `wsum` comparison is recorded for 2 to 1 only. The other direction
appears in the recording without a comparison: in drill 4 the group resumed
at world size 2 from a checkpoint saved at world size 1 (`saved_world=1`), and
it loaded without error. A full 2 to 1 to 2 round trip, with `wsum` compared
at each hop, was run once on Docker, outside the script. It is not in the
transcript this chapter quotes, so do not count it as part of the captured
run. Run it yourself if you rely on it.

Compare `wsum` only at the same step on both sides. The lab's `load_s` value
is the load time in seconds, `0.13` here. It is a measurement of this run and
says nothing about a larger model.

#### Drill 3: an eviction that does not spend the budget

This is step 14. Drill 1 showed that a plain delete spends the budget. A node
drain or an eviction is different: the cluster asked for the Pod to leave, not
the Pod failing. Kubernetes marks such a Pod with a `DisruptionTarget`
condition, and a rule can match that condition. This drill tests whether it
does.

The rules in this drill are the pair shown in the section on evictions: a
`podFailurePolicy` on the child Job with a `FailJob` action for
`DisruptionTarget`, and a JobSet rule named `evicted` that matches the reason
`PodFailurePolicy` and takes the action `RestartJobSetAndIgnoreMaxRestarts`.
The `maxRestarts` is 1. The JobSet docs have a [matching
example][podfailure-example]. The Job's own failure policy is covered in
[01.07](../01-core-workloads/07-jobs-and-cronjobs.md).

The first two evictions go through the Eviction API:

<!-- gate: output -->

```text
--- eviction 1 through the Eviction API
["DisruptionTarget/EvictionByEvictionAPI/True"]
the old rank 0 logged step 30 last; the new one resumed at step 30: 0 steps lost; 7 s from the kill to the first new step
{"restarts":1,"restartsCountTowardsMax":null,"jobRestarts":[{"rj":"rank","restarts":null,"countTowardsMax":null}],"conditions":[]}
--- eviction 2 through the Eviction API
["DisruptionTarget/EvictionByEvictionAPI/True"]
the old rank 0 logged step 54 last; the new one resumed at step 50: 4 steps lost; 6 s from the kill to the first new step
{"restarts":2,"restartsCountTowardsMax":null,"jobRestarts":[{"rj":"rank","restarts":null,"countTowardsMax":null}],"conditions":[]}
```

Each eviction sets the Pod's `DisruptionTarget` condition, with the reason
`EvictionByEvictionAPI` and status `True`. The restart counter goes up, but
`restartsCountTowardsMax` stays `null`. The budget is untouched.

The first eviction lost no steps. That is a timing coincidence. The kill
landed just after the save at step 30, so nothing had run since the last
save. The second eviction lost 4 steps, which is the normal case. Do not read
the zero as a property of evictions. An eviction costs what a plain delete
costs, in steps. It only differs in whether it spends the budget.

A plain delete of the same Pod is different. It sets no `DisruptionTarget`
condition, so the rule does not match and the default `RestartJobSet` applies:

<!-- gate: output -->

```text
--- a plain delete of the same Pod: no DisruptionTarget, so the default RestartJobSet applies and spends the budget
"DisruptionTarget conditions on the deleted Pod: 0"
```

```bash
js_status evict
```

<!-- gate: output -->

```text
{"restarts":3,"restartsCountTowardsMax":1,"jobRestarts":[{"rj":"rank","restarts":null,"countTowardsMax":null}],"conditions":[]}
```

The plain delete raised `restarts` to 3 and `restartsCountTowardsMax` to 1.
So the two evictions did not count and the one plain delete did. That is the
point of the rule.

A second plain delete is deliberate. The budget is now spent, so it ends the
JobSet:

```bash
js_status evict
```

<!-- gate: output -->

```text
{"restarts":3,"restartsCountTowardsMax":1,"jobRestarts":[{"rj":"rank","restarts":null,"countTowardsMax":null}],"conditions":["Failed/ReachedMaxRestarts"]}
```

The evictions do not count because of the JobSet rule's action. The lab's rule
`evicted` takes `RestartJobSetAndIgnoreMaxRestarts` on the reason
`PodFailurePolicy`, which the [JobSet types][jobset-types] describe as bumping
`restarts` only. The Job layer did its part first: `FailJob` on
`DisruptionTarget` turned the eviction into a failed Job with that reason, so
the JobSet rule had something to match. A plain delete never gets the
condition, so it never reaches the rule.

Two cautions for production. A Job's `onPodConditions` pattern matches a
condition type and a status and nothing else: the
`PodFailurePolicyOnPodConditionsPattern` in the [Kubernetes API types][batch-types]
has a `type` and a `status` and no `reason`. So one rule on `DisruptionTarget`
covers every reason the condition can carry, and the [disruption page][disruptions]
lists them: preemption, node-pressure eviction, a drain and a garbage-collected
Pod. The JobSet rule only sees the Job's reason `PodFailurePolicy`, so all of
them take the one JobSet action. The API cannot give a drain one action and a
preemption another. With `RestartJobSetAndIgnoreMaxRestarts` that makes every
`DisruptionTarget` exit a free restart with no cap, a node-pressure eviction
loop included. Alert when `status.restarts` grows while
`status.restartsCountTowardsMax` does not, and keep `activeDeadlineSeconds` as
the outer bound. And the lab observed only the Eviction API and a plain delete.
Check which reason your cluster sets for a spot reclaim or a preemption before
you trust the budget to hold. The production notes below list them.

#### Drill 4: torchrun elastic with a RestartJob rule

This is step 15. Each rank is its own child Job of one JobSet, and torchrun
runs in elastic mode on the c10d rendezvous with `--nnodes=1:2` and
`--max-restarts=3`. The JobSet's own `maxRestarts` is 6. One failure policy
rule, named `oneRank`, uses the action `RestartJob` on the `rank` replicated
job. That action recreates only the Job that failed and leaves the other Job
running. It is an alpha action behind a feature gate, so the gate from step 9
has to be on. Each rule name must be free of hyphens, which is why the rule is
`oneRank`.

This is the elastic launch as `12-21.sh` generates it, written out. These are
fragments of a rank's Pod spec, not a manifest to apply. The command goes in
the container, the variable in its `env`, and `--fail-backoff` belongs to
the training program's own arguments. `$n` is the JobSet's name, `el` here:

```bash
torchrun --nnodes=1:2 --nproc-per-node=1 --rdzv-backend=c10d \
  --rdzv-endpoint=$n-rank-0-0.$n:29400 --rdzv-id=$n \
  --rdzv-conf=last_call_timeout=5,keep_alive_interval=2,keep_alive_max_attempt=3 \
  --max-restarts=3
# env of every elastic Pod:  TORCH_DISABLE_SHARE_RDZV_TCP_STORE=1
# arguments of train.py, after the torchrun ones:  --fail-backoff 8
```

The drill has three moves: lose rank 1, bring it back, then lose rank 0,
which hosts the c10d store.

**Lose rank 1.** The lab has one worker node. Cordon it, so that a replacement
Pod has nowhere to go. Then force-delete rank 1's Pod with a grace period of
0. A forced delete looks like a lost node, not a clean exit. Rank 0 keeps
running, and torchrun re-forms the group with one rank. In the lab, `$p0`
holds rank 0's Pod name.

```bash
kubectl -n "$NS" logs "$p0" | grep -E 'resumed|start step' | sed 's/^t=[0-9.]* //'
kubectl -n "$NS" get pods -l jobset.sigs.k8s.io/jobset-name=el -o custom-columns=NAME:.metadata.name,PHASE:.status.phase
js_status el
```

<!-- gate: output -->

```text
world=2 start step=0 (no checkpoint)
world=1 resumed step=20 saved_world=2 from=step-000020 load_s=0.13 wsum=-368.710633
NAME                PHASE
el-rank-0-0-bzvfg   Running
el-rank-1-0-7ljdg   Pending
{"restarts":0,"restartsCountTowardsMax":null,"jobRestarts":[{"rj":"rank","restarts":[0,1],"countTowardsMax":[0,1]}],"conditions":[]}
```

The group dropped to one rank and resumed from the step 20 checkpoint that two
ranks had saved. Rank 0 was not recreated: it is still the same Pod. Only the
rank 1 Job was restarted, and its Pod stays Pending for as long as the node is
cordoned. The JobSet's own `restarts` is 0. The per-Job lists have one entry
for each child Job, in index order, so `[0,1]` says that the Job of rank 0 has
restarted 0 times and the Job of rank 1 once, and that the restart counted
towards the budget.

**Bring rank 1 back.** Uncordon the node. The recreated rank 1 Pod starts and
joins the rendezvous. Rank 0 then restarts its worker process inside the same
Pod, so that the group can admit the new rank. Rank 0 keeps its Pod name.

```bash
kubectl -n "$NS" logs "$p0" | grep -E 'resumed|start step' | sed 's/^t=[0-9.]* //'
echo "rank 0 is still Pod $p0: $([ "$(pod_of el 0)" = "$p0" ] && echo yes || echo no)"
js_status el
```

<!-- gate: output -->

```text
world=2 start step=0 (no checkpoint)
world=1 resumed step=20 saved_world=2 from=step-000020 load_s=0.13 wsum=-368.710633
world=2 resumed step=40 saved_world=1 from=step-000040 load_s=0.12 wsum=-307.947813
rank 0 is still Pod el-rank-0-0-bzvfg: yes
{"restarts":0,"restartsCountTowardsMax":null,"jobRestarts":[{"rj":"rank","restarts":[0,1],"countTowardsMax":[0,1]}],"conditions":[]}
```

The group grew back to two ranks and resumed at step 40. The checkpoint that
was written at world size 1 loaded at world size 2 (`saved_world=1`). The
restart counts did not move while the group grew. A membership change does
not spend torchrun's `--max-restarts`, and here it did not spend the JobSet's
budget either: the rank 1 restart was counted when the Pod was lost, not when
it came back.

**Lose rank 0.** This is deliberate. In this layout the agent on the rank 0
machine hosts the c10d store, because that machine matches `--rdzv-endpoint`
(see the [source][dr] below). Killing rank 0 the same way shows what the
survivor does. The last lines of rank 1's log are these:

<!-- gate: output -->

```text
    raise RendezvousConnectionError(
torch.distributed.elastic.rendezvous.api.RendezvousConnectionError: The connection to the C10d store has failed. See inner exception for details.
```

The survivor's agent lost the store and exited. Its Job failed, and the
`oneRank` rule restarted that Job too. Both Pods were recreated, which the
creation times show, about three seconds apart. The restart lists are now
`[1,2]`: the Job of rank 0 restarted once and the Job of rank 1 twice. The
new group resumed at step 40, from the checkpoint the one-rank group had
saved. So `RestartJob` kept the survivor alive when a rank was lost, and it
could not when the lost rank held the store.

```bash
kubectl -n "$NS" get pods -l jobset.sigs.k8s.io/jobset-name=el -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,CREATED:.metadata.creationTimestamp
js_status el
kubectl -n "$NS" logs "$(pod_of el 0)" | grep -E 'resumed|start step' | sed 's/^t=[0-9.]* //' | tail -2
```

<!-- gate: output -->

```text
NAME                PHASE     CREATED
el-rank-0-0-bhbpc   Running   2026-12-21T21:29:37Z
el-rank-1-0-cs5p4   Running   2026-12-21T21:29:40Z
{"restarts":0,"restartsCountTowardsMax":null,"jobRestarts":[{"rj":"rank","restarts":[1,2],"countTowardsMax":[1,2]}],"conditions":[]}
world=2 resumed step=40 saved_world=1 from=step-000040 load_s=0.13 wsum=-307.947813
```

The elastic drill did not time the resume, and it did not record the last step
before either loss. Rank 1 was lost at step 25 or later and the group resumed
at step 20, so at least 5 steps were lost. The step lost for rank 0 is not
known.

The three restarts so far (one for rank 1, then two more) all count towards the
budget of `RestartJob`, which the JobSet's source shares with `maxRestarts`:
3 of the 6 allowed. A real run needs that budget sized for the failures it
expects.

**What was set when scale-up worked.** A late replacement of rank 1 joined a
running rank 0 in the recorded run, and the lab sets the three settings below.
No run without them is in the transcript, so the three are present in the
working run and not shown to be necessary. The first attempts, without them,
are not in the recording (see the last section of this part).

- `TORCH_DISABLE_SHARE_RDZV_TCP_STORE=1`, set in every elastic Pod. torch reads
  it in two places in [dynamic_rendezvous.py][dr] at v2.15.0, lines 1162 and
  1210. Set to 1, `use_agent_store` is false, and `next_rendezvous` returns
  without building the TCP store server that the node which becomes rank 0
  otherwise shares. In the unrecorded development runs, with the store
  shared, a lost rank 0 closed the group and a late replacement did not join.
  With the variable set, a late replacement of rank 1 joined a running rank 0,
  as the output above shows. Why the shared store breaks the
  join was not established. Note that the store which the rendezvous itself
  uses is still hosted by the rank 0 agent with the variable set, which is why
  losing rank 0 still ended the survivor above.
- `keep_alive_interval=2` and `keep_alive_max_attempt=3`, passed in
  `--rdzv-conf`. The defaults are 5 and 3. A dead node is dropped from the
  rendezvous only after its keep-alive lapses, which takes the interval times
  the number of attempts (6 s here, 15 s by default). Gloo reports a dead peer
  at once, so the surviving agent starts a new round long before that, and a
  replacement that joins during the round is counted only after the dead node
  has lapsed.
- `--fail-backoff 8`, an argument of the training program. After a failed
  collective the program sleeps 8 s before it exits, which is longer than
  the 6 s window, so the next round does not still count the dead node.

`last_call_timeout=5` is also set in `--rdzv-conf`. It is the extra wait once
the minimum number of nodes has joined, and it is not one of the three. The
[elastic page][torch-elastic] for the same release describes the c10d backend
and the `--max-restarts` option.

#### Drill 5: a hung rank

This is step 16. A dead rank fails fast. A hung rank does not fail at all
until something times out. Its Pod stays Running, and the other rank waits
inside a collective. This drill stops rank 1's worker with SIGSTOP and
measures how long the group takes to recover. It runs twice, on the same group
shape as drill 1 with `maxRestarts` 3 and then 1. The first run sets the
process-group timeout to 20 s. The second sets it to 600 s and adds a Job
deadline.

```bash
kubectl -n "$NS" exec "$(pod_of hang 1)" -- sh -c 'kill -STOP $(cat /tmp/worker.pid) && echo "rank 1 worker stopped"'
```

<!-- gate: output -->

```text
rank 1 worker stopped
```

In the first run, gloo, the collective library of the CPU backend, raised
after 20 s on rank 0. The recovery took 35 s from the stop to the first new
step. The gloo default for a process group in this build is 30 minutes, which
`torch.distributed.constants.default_pg_timeout` prints as `0:30:00` in the
2.15.0+cpu image ([constants.py at v2.15.0][constants]), so a run that sets no
timeout waits that long.

<!-- gate: output -->

```text
world=2 resumed step=30 saved_world=2 from=step-000030 load_s=0.15 wsum=-302.252152
the old rank 0 logged step 32 last; the new one resumed at step 30: 2 steps lost; 35 s from the kill to the first new step
rank 0 said, before its Pod was replaced:
rank=0 collective failed: [/__w/pytorch/pytorch/third_party/gloo/gloo/transport/tcp/unbound_buffer.cc:129] Timed out waiting 20000ms for send oper
[rank0]: RuntimeError: [/__w/pytorch/pytorch/third_party/gloo/gloo/transport/tcp/unbound_buffer.cc:129] Timed out waiting 20000ms for send operation to complete
{"restarts":1,"restartsCountTowardsMax":1,"jobRestarts":[{"rj":"rank","restarts":null,"countTowardsMax":null}],"conditions":[]}
```

The collective error is the fast path. The error exits rank 0, its Job fails,
and the group restarts on the default failure policy, which spends one unit of
the budget.

Now the outer bound. The second run sets the process-group timeout to 600 s,
so the collective would not raise for ten minutes, and gives each child Job
`activeDeadlineSeconds: 75`. The Job's deadline ends the hang, and the events
show it:

```bash
kubectl -n "$NS" get events --field-selector involvedObject.kind=Job -o custom-columns=REASON:.reason,MESSAGE:.message | grep DeadlineExceeded | head -n 2 | cut -c1-140
js_status hang2
```

<!-- gate: output -->

```text
DeadlineExceeded       Job was active longer than specified deadline
# ...
{"restarts":1,"restartsCountTowardsMax":1,"jobRestarts":[{"rj":"rank","restarts":null,"countTowardsMax":null}],"conditions":["RestartingJobSet/DefaultFailurePolicy"]}
```

The child Job failed with `DeadlineExceeded` 62 s after the stop. A Job that
passes its `activeDeadlineSeconds` becomes Failed with that reason, as the
[Job documentation][jobdocs] describes. The JobSet then restarted on its
default policy, and the condition says so.

Two bounds are at work here, and you should set both on purpose. The
collective timeout is the quick one: it names the stall and fails the rank in
seconds. The Job deadline is the outer one, and it is blunt. It counts from
the start of the Job, not from the stall, which is why it fired 62 s after the
stop and not 75 s. It also caps the whole run time of the Job, so on a run
that lasts days it can only be set to the longest run you would accept, and it
bounds a hang loosely. On GPUs the collective bound is the NCCL watchdog and
`TORCH_NCCL_ASYNC_ERROR_HANDLING`. This chapter cites them and does not run
them. The Llama 3 paper says it uses PyTorch's built-in NCCL flight recorder,
and that its system monitors the communication library and "automatically
times out when such a stall is detected" ([arXiv 2407.21783][llama3],
section 3.3.4).

#### Drill 6: a SIGTERM flush, inside and outside the grace period

This is step 17. When the kubelet deletes a Pod, it sends SIGTERM and waits
for the grace period before it kills the container. The training program has
a `--sigterm-save` flag. On SIGTERM it sets a flag, and at the next step every
rank all-reduces that flag, so all of them learn that one rank was told to
stop. They save together at that step, and the program exits with 143. The
save helps only if it finishes inside the grace period. The grace period is
the Pod's `terminationGracePeriodSeconds`, explained in
[01.02](../01-core-workloads/02-health-and-lifecycle.md).

The lab runs the drill twice on the same two-rank group, which has no
`podFailurePolicy`, so each deletion is a counted restart. Each save is
75 MiB, and the lab throttles the writer to 20 MiB/s, so a save takes about
3.6 s, as the `took_s` value below shows. The flush does not avoid the
restart. It avoids the lost steps.

**Inside the grace period.** Delete rank 1 with a 30 s grace period while rank
0 is at step 47.

<!-- gate: output -->

```text
world=2 resumed step=48 saved_world=2 from=step-000048 load_s=0.16 wsum=-6942.111712
the old rank 0 logged step 48 last; the new one resumed at step 48: 0 steps lost; 12 s from the kill to the first new step
NAME                  PHASE
term-rank-0-0-h6gh5   Running
term-rank-1-0-7hlrr   Running
{"restarts":1,"restartsCountTowardsMax":1,"jobRestarts":[{"rj":"rank","restarts":null,"countTowardsMax":null}],"conditions":[]}
the old rank 0 logged: ckpt step-000048 mode=sync blocked_s=3.61 wsum=-6942.111712
the old rank 0 logged: saved-on-sigterm step=48 took_s=3.66
in the run directory: latest step-000040 step-000048 (latest: step-000048)
```

The save at step 48 took 3.66 s, inside the 30 s grace period, and the run
lost nothing. The new rank resumed at step 48, and `latest` points at
`step-000048`.

**Outside the grace period.** Delete rank 1 with a 2 s grace period while rank
0 is at step 69. The save takes longer than 2 s, so the grace period runs out
during it.

<!-- gate: output -->

```text
world=2 resumed step=48 saved_world=2 from=step-000048 load_s=0.16 wsum=-6942.111712
the old rank 0 logged step 70 last; the new one resumed at step 48: 22 steps lost; 11 s from the kill to the first new step
NAME                  PHASE
term-rank-0-0-jx4l2   Running
term-rank-1-0-x9zx9   Running
{"restarts":2,"restartsCountTowardsMax":2,"jobRestarts":[{"rj":"rank","restarts":null,"countTowardsMax":null}],"conditions":[]}
the old rank 0 logged: [rank0]:     t1 = time.time(); save("sync"); log(f"saved-on-sigterm step={app.step} took_s={time.time() - t1:.2f}")
in the run directory: latest step-000040 step-000048 step-000070.partial (latest: step-000048)
```

The old rank 0 had reached step 70. Reading the program, rank 1 was killed
2 s after its SIGTERM, which was part way through a save that takes 3.6 s,
and rank 0's collective then failed. The log
quotes only the line of the save call, as a traceback frame, because the
program re-raises the collective error. The directory `step-000070.partial` is
left behind. `latest` still points at `step-000048`, so the new rank resumed
from step 48 and 22 steps were lost. Nothing committed a half written
checkpoint, which is what the commit protocol is for. The sign that the flush
failed is the partial directory beside the older checkpoint.

The fix is a grace period that covers the save, with some margin. Set
`terminationGracePeriodSeconds` on the Pod template. The field is explained in
[01.02](../01-core-workloads/02-health-and-lifecycle.md).

#### Drill 7: Kueue preempts a TrainJob

Steps 18 and 19. Kueue 0.21.1 has a TrainJob integration under the framework
name `trainer.kubeflow.org/trainjob`. The lab enables it next to the Job and
JobSet integrations, so all three go through one queue. Kueue sets `suspend` on
the TrainJob through a webhook and unsuspends it when it is admitted. The
[Kueue TrainJob guide][kueue-trainjob] describes the labels. For the queue
model, see [12.03](03-batch-and-gang-scheduling.md) and
[12.16](16-sharing-a-gpu-fleet.md).

Install Kueue with the chart, then wait for the controller. The chart's
manager runs under `restricted` in its own namespace. The lab's values file
replaces the whole manager config, and keeps only three integrations:
`batch/job`, `jobset` and `trainjob`. On a cluster of your own, add the
TrainJob line to the chart's default list and do not copy this file over it,
or you lose the chart's other settings and integrations:

```bash
helm install kueue "kueue-$KUEUE_V.tgz" -n "$KQNS" --wait --timeout 5m -f kueue-values.yaml 2>&1 | grep -E '^(NAME|NAMESPACE|STATUS)'
kubectl -n "$KQNS" rollout status deploy/kueue-controller-manager --timeout=180s
kubectl -n "$KQNS" get configmap kueue-manager-config -o jsonpath='{.data.controller_manager_config\.yaml}' | grep -A4 'integrations'
```

<!-- gate: output -->

```text
NAME: kueue
NAMESPACE: p12-21-kueue
STATUS: deployed
deployment "kueue-controller-manager" successfully rolled out
integrations:
  frameworks:
  - batch/job
  - jobset.x-k8s.io/jobset
  - trainer.kubeflow.org/trainjob
```

Then apply the queues. The file holds a ResourceFlavor, a ClusterQueue, a
LocalQueue, and two WorkloadPriorityClasses, `p12-21-low` at 100 and
`p12-21-high` at 1000. The ClusterQueue has a nominal quota of 1.5 CPU and
4 Gi of memory, and `preemption.withinClusterQueue: LowerPriority`. The two
ranks request 0.5 CPU each, and the urgent Job requests 1 CPU, so the two
cannot be admitted together.

```bash
kubectl apply -f queues.yaml
kubectl get clusterqueue p12-21-cq
```

<!-- gate: output -->

```text
resourceflavor.kueue.x-k8s.io/p12-21-default unchanged
clusterqueue.kueue.x-k8s.io/p12-21-cq unchanged
localqueue.kueue.x-k8s.io/p12-21-lq unchanged
workloadpriorityclass.kueue.x-k8s.io/p12-21-low unchanged
workloadpriorityclass.kueue.x-k8s.io/p12-21-high unchanged
NAME        COHORT   PENDING WORKLOADS
p12-21-cq            0
```

The TrainJob is named `queued`, at priority 100 through the priority class
label. The lab's `wl` helper prints the Workload conditions for a name. Once
the TrainJob is admitted and its Pods are ready, the conditions read as shown
in [The footprint](#the-footprint) below.

Now the preemption. At rank 0's step 36, submit a Job named `urgent` at
priority 1000, through the same queue. Kueue needs the quota that the
TrainJob holds, so it evicts the TrainJob.

```bash
wl queued
wl urgent
kubectl -n "$NS" get trainjob queued -o jsonpath='suspend={.spec.suspend}{"\n"}'
kubectl -n "$NS" get pods -l jobset.sigs.k8s.io/jobset-name=queued -o name | wc -l
```

<!-- gate: output -->

```text
TrainJob/queued priority=100: Evicted(Preempted) Preempted(InClusterQueue) Requeued(Preempted)
Job/urgent priority=1000: QuotaReserved(QuotaReserved) Admitted(Admitted)
suspend=true
0
```

The TrainJob is suspended and has no Pods. Its `spec.suspend` is `true`, and
the Pod count is 0. The urgent Job holds the quota.

When the urgent Job releases the quota, Kueue readmits the TrainJob. It starts
again from its last checkpoint.

```bash
wl queued
echo "$R" | sed 's/^t=[0-9.]* //'
```

<!-- gate: output -->

```text
TrainJob/queued priority=100: QuotaReserved(QuotaReserved) Admitted(Admitted) Requeued(Preempted) PodsReady(Started)
world=2 resumed step=30 saved_world=2 from=step-000030 load_s=0.12 wsum=-302.252152
```

The lab then prints what the preemption cost:

<!-- gate: output -->

```text
preempted at step 36; resumed at step 30: the steps since the last checkpoint were lost (this run has no SIGTERM flush)
```

The TrainJob was at step 36 when it was preempted and resumed at step 30. The
six steps since the last checkpoint, which were saved every ten steps, were
lost. This run has no SIGTERM flush, so nothing saved at the moment of
eviction. Drill 6 shows the case where a flush does save. The workload
conditions show the order Kueue used: `Evicted(Preempted)` and `Requeued` on
the TrainJob, `QuotaReserved` and `Admitted` for the urgent Job, and later
`Admitted` again for the TrainJob once the quota came back. Kueue decided who
holds the capacity, and the framework decided what the run kept. Nothing about
the checkpoint passed through Kueue.

The drill gives steps lost and does not give the time to resume: it did not
time the gap between the eviction and the first new step.

#### The footprint

These are the lab's memory samples, from steps 19 and 20. The first was taken
with Kueue, Trainer, JobSet and both ranks running, before the preemption. The
second was taken at the end. The `docker stats` output reports each node
container against the 15.61 GiB of memory that Docker sees on the runner, and
the node containers have no limit of their own. The Pod figures come from
`crictl stats` on the worker, which reports each container's working set.

```bash
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$CLUSTER-control-plane" "$W"
cat /proc/pressure/memory 2>/dev/null || echo "(no /proc/pressure/memory on this host)"
docker exec "$W" crictl stats -o json 2>/dev/null | jq -r '.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p12-21")) | "\(.attributes.labels["io.kubernetes.pod.name"]) \(.attributes.metadata.name) \((.memory.workingSetBytes.value | tonumber) / 1048576 | floor) MiB"' | awk '{print; t += $3} END {print "working set of these Pods, in total: " t " MiB"}'
wl queued
```

<!-- gate: output -->

```text
p12-21-train-control-plane 1.084GiB / 15.61GiB
p12-21-train-worker 1.278GiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=483
full avg10=0.00 avg60=0.00 avg300=0.00 total=409
jobset-controller-74cc64bbd8-zbrrq controller 22 MiB
queued-node-0-0-8gmqk node 444 MiB
kueue-controller-manager-74f6c799c6-vhgkk manager 61 MiB
kubeflow-trainer-controller-manager-6c888bdc9-fbvhq manager 32 MiB
queued-node-0-1-hb4wj node 460 MiB
working set of these Pods, in total: 1019 MiB
TrainJob/queued priority=100: QuotaReserved(QuotaReserved) Admitted(Admitted) PodsReady(Started)
```

The two node containers read 2.36 GiB together. The `some` line of the memory
pressure was 0.00 over ten seconds in the first sample, so the node was not
short of memory. The controllers used 22 to 61 MiB each, and the Pods of the
queued TrainJob, both ranks and the three controllers together, came to
1,019 MiB. The rest was not broken down. It includes the kind node processes
and whatever else the two containers hold. Both samples are single
readings, not a peak over the run.

The second sample was taken after the preemption and the readmission, at the
end of the run.

```bash
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$CLUSTER-control-plane" "$W"
cat /proc/pressure/memory 2>/dev/null || echo "(no /proc/pressure/memory on this host)"
docker exec "$W" du -sh /var/local-path-provisioner
docker image inspect "$IMG" --format 'training image {{.Size}} bytes'
```

<!-- gate: output -->

```text
p12-21-train-control-plane 1.065GiB / 15.61GiB
p12-21-train-worker 1.28GiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=484
full avg10=0.00 avg60=0.00 avg300=0.00 total=410
844M    /var/local-path-provisioner
training image 323396938 bytes
```

The local-path provisioner's directory on the worker held 844M at the end of
the run. That is every run directory of the lab, since each drill checkpointed
to its own directory on the one volume, and not the size of one checkpoint.
The training image is 323,396,938 bytes.

### Cleanup

The lab's last step removes the cluster, the training image and the work
directory, and then checks the results. Its output ends with the number of
failed checks:

<!-- gate: output -->

```text
checks failed: 0
```

If you run the steps by hand, delete the kind cluster, the image and the work
directory when you finish. The lab script does all three.

### What did not work the first time

The drills above passed only after these problems were fixed. This is the
third recording of the lab, and each item is a lesson about the setup, not
about training itself.

- **numpy was missing.** The first distributed checkpoint save failed with
  `RuntimeError: Numpy is not available`. DCP's `gather_object` calls
  `Tensor.numpy()`, so the image needs numpy. The fix adds numpy 2.5.5 to the
  hash-pinned list, with a cp312 wheel hash for each architecture. The 2.5.5
  release needs Python 3.12 or later.
- **The rule name `one-rank` was rejected.** The JobSet webhook accepts only
  rule names that match `^[A-Za-z]([A-Za-z0-9_,:]*[A-Za-z0-9_])?$`. A hyphen
  is not in that set. The rule is `oneRank`.
- **RestartJob was refused with the gate off.** The webhook answered that the
  RestartJob actions are not allowed while the `RestartJob` feature gate is
  disabled. The gate is alpha and off by default. The chart sets it through the
  `controller.featureGates` map, which needs a controller restart after a Helm
  upgrade. The lab shows the refusal on purpose and then turns the gate on in
  step 9.
- **An immediate replacement did not join.** The elastic drill first deleted
  rank 1 and let the replacement start at once. It timed out waiting on the
  store. After the node was cordoned and uncordoned, the replacements failed
  with `RendezvousClosedError`. Those runs were on a development cluster and
  were not recorded. The three settings in drill 4 fixed the join, and the
  recorded drill cordons the node so that the group stays at one rank long
  enough to show it.
- **A step saved twice broke the DCP rename.** The rename from
  `step-N.partial` to `step-N` fails with `Directory not empty` when `step-N`
  already exists. That happens when a rank is killed between the rename and
  the latest-pointer update, resumes from an older step, and saves the same
  step again. The lab removes the old directory before the second save.
- **The first recording has two blank steps.** In run 50862915610, step 19 is
  blank, most likely because the Kueue webhook was not ready when the TrainJob
  was submitted, and the script now retries the apply until the webhook
  answers. The 2 s SIGTERM
  drill of step 17 found no Pod in that run. The cause was not found, and it did
  not come back in the second and third recordings.
- **A kind create failed once during development, under load.** The script
  prints the tail of kind's log when that happens and stops.

## Cited, not run

This section names what the lab did not run. Each item has its source, or says
what was not checked. None of them shows output in this chapter.

- **The NCCL watchdog, `TORCH_NCCL_ASYNC_ERROR_HANDLING` and the NCCL flight
  recorder.** These are the GPU side of a collective timeout. The lab has no
  GPU, so nothing here runs them, and its 20 s timeout is a gloo process-group
  timeout on CPU. The Llama 3 paper says it uses PyTorch's NCCL flight recorder
  and that its system monitors the communication library and "automatically
  times out when such a stall is detected" ([Llama 3][llama3],
  section 3.3.4).
- **Elastic training under a TrainJob, and with one Indexed Job of
  `completions: 2`.** A TrainJob with `numNodes: 2` becomes one Indexed Job,
  and its API has no field for `--nnodes=1:2`: the source carries a TODO at
  line 276 of [`trainjob_types.go`][trainjob-types]. The Indexed Job shape,
  with a `backoffLimit` above 0 and a `podFailurePolicy`, is named in the
  chapter and not run. The elastic flags are in the
  [PyTorch elastic docs][torch-elastic]. The lab's elastic run used one child
  Job per rank.
- **The legacy PyTorchJob.** The table maps its fields to the TrainJob's, and
  the lab applies none of it. [12.04](04-distributed-training.md) shows it as
  not run. The mapping follows the [migration guide][migration] and the
  [type files][pytorchjob-types] of Training Operator v1.9.4.
- **The Llama 3 reliability figures.** They are worked as arithmetic only: 466
  interruptions, 47 planned and 419 unexpected, and "higher than 90%" effective
  training time over a 54-day snapshot ([Llama 3][llama3], section 3.3.4). The
  lab's `llama3` subcommand checks that 466 = 47 + 419. Table 5 of the paper
  does not agree with itself: its Faulty GPU row reads 148 and 30.1 percent,
  and 148 of 419 is 35.3 percent. This chapter uses only the totals in the
  text.
- **Young and Daly in the original papers.** The formulas were read in
  [Aupy et al.][aupy], which quotes Young (1974, CACM 17(9), 530-531) and Daly
  (Future Generation Computer Systems 22(3), doi
  10.1016/j.future.2004.11.016). Neither original was fetched.
- **Checkpoint storage other than EBS gp3.** The lab sized one gp3 volume
  from the [AWS documentation][gp3]. The throughput tables for EFS, FSx for
  Lustre and object stores were not obtained, so no numbers for them appear.
- **Real storage throughput and real GPU checkpoint sizes.** The lab throttles
  one writer to 20 MiB/s as a stand-in and trains a model of 75 MiB of state on
  CPU. Its `async_save` blocked time leaves out the device-to-host copy a GPU
  run pays. DCP's behaviour is read from
  [`state_dict_saver.py`][state-dict-saver] at v2.15.0.
- **The 2 to 1 to 2 restore as a script step.** The recording has the 2 to 1
  restore with a `wsum` comparison, and the 1 to 2 direction inside drill 4
  without one. The full round trip was run once on Docker, outside the
  recording.
- **The cause of the elastic scale-up settings.** The three settings in drill 4
  made a late replacement join. Why is not established. The source read is
  [`dynamic_rendezvous.py`][dr], lines 1162 and 1210.
- **The checks on the security controls.** The default-deny NetworkPolicy
  denying outside traffic is shown in [12.04](04-distributed-training.md), not
  here. The RBAC on `TrainingRuntime`, the checksum of a checkpoint and the
  read-only mount for readers are recommendations and were not run.
- **The reason a spot reclaim leaves on a Pod.** The lab saw only an Eviction
  API call and a plain delete. The reasons that [Kubernetes lists][disruptions]
  for a node shutdown and for a deleted node were not triggered.
- **Kueue 0.21.2.** The lab pins 0.21.1. The 0.21.2 release of 2026-12-17 is a
  bug-fix patch that the chapter was not run against
  ([releases][kueue-releases]).
- **Ray Train checkpointing.** Ray Train has its own checkpoint API and
  failure handling. It is covered in
  [12.23](23-ray-on-kubernetes.md), which resumes a Ray Train run after a killed
  worker.

## How it works under the hood

A restart does three things at once: it creates a new set of Pods, it leaves
a checkpoint that a new rank can read, and it counts against a budget. Each
of the three has a sharp edge.

**Why a rename is the commit.** A save writes into a directory named
`step-N.partial`. It becomes `step-N` only when every rank has finished, and
the rename is the step that makes the new name visible. A reader should load
only what `latest` names, so a save that was killed half way leaves a
`.partial` directory that the next resume skips. The lab's volume is a local
filesystem, where renaming a directory is a single step. A store without an
atomic rename needs another single write as the commit, such as a marker
written last, and the lab does not run that case. The rename has its own trap.
The lab found that renaming to `step-N` fails with `Directory not empty` when
`step-N` already exists. That happens when a rank was killed between the
rename and the update of the latest pointer, and the job then resumed from
an older step and saved again. The lab removes the old directory before the
rename.

**A DCP save is one call on every rank.** The PyTorch Distributed Checkpoint
(DCP) save is SPMD: each rank takes part in the same call and saves only its
local shards ([DCP docs][dcp]). A load "will try to read the least amount of
data necessary", and DCP "handles load-time resharding", so a checkpoint saved
on two ranks can be loaded on one. The lab did that, and the resumed rank
printed:

<!-- gate: output -->

```text
world=1 resumed step=20 saved_world=2 from=step-000020 load_s=0.13 wsum=-368.710633
```

**The save has its own process group in the lab.** `train.py` creates a
second gloo group for the checkpoint's collectives and passes it to DCP, apart
from the group that carries training. The idea is that the save's collectives
cannot be confused with the training step's, and that the save can carry its
own timeout. The lab gives both groups the same timeout and does not test what
a stalled save does to the training group. The default timeout for a non-NCCL
group in the CPU build of torch 2.15.0 is `0:30:00`. That value was checked by
running it in the image.

**JobSet recreates the whole set, and names the ranks.** The lab's JobSet
uses `restartStrategy: Recreate`. A group restart deletes every child Job and
creates them again, so the survivor restarts too. The lab showed this: both
Pod UIDs changed after one rank was deleted. Each Pod gets a stable DNS name
from the headless Service that JobSet creates for the set. The pattern is
`<jobset>-<replicatedJob>-<jobIndex>-<podIndex>`, and the lab's first rank
was `grp-rank-0-0.grp` ([JobSet concepts][jobset-concepts]). The TrainJob's torch plugin
uses the same pattern for its rendezvous address: `PET_MASTER_ADDR` is
`<trainjob>-node-0-0.<trainjob>`. A rank that restarts comes back at the
same address.

**The restart budget is shared.** JobSet keeps two kinds of counter. The
whole-set counters are `restarts` and `restartsCountTowardsMax`. Each
replicated Job has `jobRestarts` and `jobRestartsCountTowardsMax` for its own
restarts. The source gives the rule as
`restartsCountTowardsMax + sum(jobRestartsCountTowardsMax) < maxRestarts`
([JobSet types][jobset-types]). With `maxRestarts: 2`, the third counted
failure fails the set. After the third delete of drill 1 the lab showed:

<!-- gate: output -->

```text
{"restarts":2,"restartsCountTowardsMax":2,"jobRestarts":[{"rj":"rank","restarts":null,"countTowardsMax":null}],"conditions":["Failed/ReachedMaxRestarts"]}
```

**The c10d store lives in an agent.** `torchrun` with `--rdzv-backend=c10d`
keeps its key-value store in one agent, the one on the machine that matches
`--rdzv-endpoint`. When that agent's Pod is lost, the survivor cannot reach
the store and exits, which the lab showed in drill 4 with a
`RendezvousConnectionError`. The lab also set
`TORCH_DISABLE_SHARE_RDZV_TCP_STORE=1` and saw a late replacement of rank 1
join a running rank 0. That is a lab observation, read against the variable in
[`dynamic_rendezvous.py`][dr] at v2.15.0. It is not a documented guarantee.

With c10d, the store lives in the endpoint host's agent, so losing that Pod
ends the survivor. The options are to accept the group restart, as the lab
does, or to use the `etcd-v2` backend with an external etcd, which the
[2.15 elastic page][torch-elastic] still lists as supported. The second option
was not run.

## Production notes

**In production, checkpoint to a volume that outlives the node, and keep
two.** A checkpoint on the node's own disk goes with the node. Keep at least
two complete checkpoints, so that a bad or partly written one does not leave
nothing to resume from.

**In production, set the interval from Young and Daly, with a measured C and
a measured R.** The lab's example fleet had a write time of 60 s and an MTBF of
10 h, and its interval came out at 2,078 s. That is an example, not a
measurement. Measure the write time on the storage you use, and the time from
a kill to the first new step, as the lab's drills report it. The formula is
only as good as those numbers.

**In production, treat async save as experimental.** DCP's `async_save` copies
the state to CPU memory and writes it from a thread. The PyTorch source calls
the feature experimental and subject to change
([`state_dict_saver.py`][state-dict-saver]). The lab used the async path
against a throttled writer on CPU, as a stand-in for a slow tier, and its
blocked time leaves out the device-to-host copy of a GPU run. Pin the torch
version, and measure the blocked time on your own hardware before you depend
on it.

**In production, decide once whether every disruption is free.** The API
cannot split them by reason. A Job rule's `onPodConditions` matches the
condition type and status only, so eviction, drain, scheduler preemption,
node-pressure eviction and a garbage-collected Pod all take the one
`DisruptionTarget` rule and the one JobSet action. The reasons below are for
reading the Pod's condition after the fact, not for choosing a rule. If the
action ignores the budget, every one of them is a free restart with no cap, so
alert when `status.restarts` grows while `status.restartsCountTowardsMax` does
not, and keep `activeDeadlineSeconds` as the outer bound.

- An eviction through the Eviction API, and a node drain, set
  `DisruptionTarget` with the reason `EvictionByEvictionAPI`. A JobSet rule
  that restarts without counting the restart keeps a drain from spending the
  budget. The lab's eviction runs show `restartsCountTowardsMax` as `null`.
- A scheduler preemption sets `PreemptionByScheduler`. Treat the restart as
  one you did not choose, and decide on its budget rule before the first
  preemption, not after it. A Kueue preemption works one level up: it
  suspends the TrainJob and the Pods go away (drill 7). The lab did not read
  a `DisruptionTarget` condition off those Pods, so do not assume a rule on one
  catches the other.
- A spot reclaim reaches the Pod as a node shutdown or as a deleted node. The
  [disruption page][disruptions] lists `TerminationByKubelet` and
  `DeletionByPodGC` among the reasons, and the lab triggered neither. Check
  what your provider sets before you write a rule for it. Until you have,
  count it as a failure.
- A plain `kubectl delete pod` sets no `DisruptionTarget` at all. The lab
  showed that it spends the budget. Say so in the runbook, so that an
  operator does not expect a free restart.

**In production, give the grace period room for one save.**
`terminationGracePeriodSeconds` must be longer than one save takes. The lab
tested this in its SIGTERM step. With a 2 s grace period, a save of 75 MiB at
20 MiB/s did not finish. The run directory kept a `.partial` directory, the
latest pointer stayed on the older step, and the rank resumed 22 steps back:

<!-- gate: output -->

```text
the old rank 0 logged step 70 last; the new one resumed at step 48: 22 steps lost; 11 s from the kill to the first new step
# ...
in the run directory: latest step-000040 step-000048 step-000070.partial (latest: step-000048)
```

**In production, bound a hang with `activeDeadlineSeconds`.** A collective
that waits forever is not a failure that the restart policy sees. The lab let
the process group timeout raise, and it set `activeDeadlineSeconds` as the
outer bound. A Job that exceeds it becomes `Failed` with the reason
`DeadlineExceeded` ([Job docs][jobdocs]). The deadline counts from the start of
the Job, so on a long run it can only be the longest run you would accept. Set
the process-group timeout as the tight bound, and size the deadline for the run.

**In production, plan spares for the repair time.** The lab's `spares`
subcommand turns a failure rate into a count. For 64 nodes at the Llama 3
hardware rate, a 48 h repair time needs 2 spares and a 168 h repair time needs
5, with a 1 percent risk target. The outputs are in the arithmetic section
above. The repair time is the number to argue about: a slower repair costs
more spares, and the pool shrinks while nodes are in repair.

**In production, never run with fsync off on a real cluster.** The lab's kind
cluster runs etcd with fsync off so that it starts fast. That is acceptable
on a throwaway lab cluster and never on one that holds state you care about.
The trade is durability for speed. A checkpoint is worth little if the
control plane loses the job that points at it.

**In production, pin the APIs that are still moving.** The Trainer API group
is `trainer.kubeflow.org/v1alpha1`, and its README says the APIs may change
([README][trainer-readme]). The JobSet actions `RestartJob` and
`RestartJobAndIgnoreMaxRestarts` sit behind an alpha feature gate that is off
by default ([`features.go`][jobset-features]). This chapter pins Trainer 2.4.0,
JobSet 0.13.1 and Kueue 0.21.1, the releases the lab used. Keep the chart value
that turns the gate on, `controller.featureGates.RestartJob`, in version
control next to the pins.

**In production, keep the security boundary around the checkpoint path.** The
ranks run under the `restricted` Pod Security level, with the ranks'
NetworkPolicy from lab step 7. Those controls constrain what a rank's
container may do and who may talk to it. They do not check what a rank writes
to the checkpoint volume, and the next resume loads it. So limit who may mount
the claim, keep write access to `TrainingRuntime` and
`ClusterTrainingRuntime` objects narrow, because a runtime sets the image and
the restart policy of every run that uses it, and verify a checksum or a
signed manifest of each committed checkpoint before a resume loads it. Loading
a checkpoint that others can write is the same risk as loading an untrusted
pickle, which [12.04](04-distributed-training.md) covers under "Outside
weights and data". Test question 5 returns to this.

## Quick Reference

Status counters on a JobSet. The lab reads them with `js_status`. The
jsonpath for each one is the field path shown:

| Counter | Field path | What moves it |
|---|---|---|
| Whole-set restarts | `.status.restarts` | Each whole-set restart |
| Counted restarts | `.status.restartsCountTowardsMax` | A restart that spends the max |
| Single-Job restarts | `.status.replicatedJobsStatus[*].jobRestarts` | `RestartJob` |
| Single-Job counted | `.status.replicatedJobsStatus[*].jobRestartsCountTowardsMax` | Counted `RestartJob` |
| Final state | `.status.conditions[*]` | `Failed`, reason `ReachedMaxRestarts` |

`null` in `restartsCountTowardsMax` means no restart has counted yet, which is
what a rule that ignores the max leaves. `js_status` prints the final state as
`Failed/ReachedMaxRestarts`.

Failure policy skeleton. This is a fragment of a JobSet, not an applied
manifest. It holds two rules: an eviction rule that does not count the
restart, then the default that does.

```yaml
spec:
  failurePolicy:
    restartStrategy: Recreate
    maxRestarts: 2
    rules:
      - name: evictionNotCounted
        onJobFailureReasons:
          - PodFailurePolicy
        action: RestartJobSetAndIgnoreMaxRestarts
      - name: otherFailuresCounted
        action: RestartJobSet
```

Rule names may not contain hyphens. The JobSet webhook rejects them.

Pod failure policy skeleton. This is a fragment of a JobSet. It goes on each
child Job, and it makes a `DisruptionTarget` failure end the Job with the
reason `PodFailurePolicy`. The Pod template needs `restartPolicy: Never`.

```yaml
replicatedJobs:
  - name: rank
    template:
      spec:
        backoffLimit: 0
        podFailurePolicy:
          rules:
            - action: FailJob
              onPodConditions:
                - type: DisruptionTarget
        template:
          spec:
            restartPolicy: Never
```

Calculator commands. The calculator is
[`checkpoint_calc.py`](../examples/checkpoint-calc/checkpoint_calc.py). Copy
its directory into a work directory as `calc/`, then run these from there. It
needs only the Python standard library.

```bash
python3 -I calc/checkpoint_calc.py size --params 70e9
python3 -I calc/checkpoint_calc.py write --size-gb 980 --mibs 2000 --writers 1
python3 -I calc/checkpoint_calc.py interval --write-s 60 --mtbf-h 10 --restart-s 300
python3 -I calc/checkpoint_calc.py llama3
```

The `goodput` subcommand takes `--write-s`, `--mtbf-h`, `--restart-s` and an
optional `--interval-s`. The `spares` subcommand takes `--nodes`,
`--rate-per-node-day`, `--repair-h` and `--risk`. Replace the example numbers
with your own measured ones.

Checklist before you run a training job on a shared cluster:

- Checkpoints go to a volume that outlives the node, and two are kept.
- The interval comes from Young and Daly, with a write time you measured.
- Every child Job has a `podFailurePolicy`, and the JobSet has the eviction
  rule.
- `terminationGracePeriodSeconds` is longer than one save.
- `activeDeadlineSeconds` is set on the child Jobs or the TrainJob, sized for
  the run, and the process-group timeout is the tight bound.
- The runbook says which exits are free (any `DisruptionTarget`) and which are
  counted (everything else, including a plain `kubectl delete pod`).
- Trainer, JobSet and Kueue are pinned, and the `RestartJob` gate is set on
  purpose.
- Only the training Pods mount the checkpoint claim, and anything that only
  reads checkpoints, such as an evaluation job, mounts it read-only.
- The ranks' NetworkPolicy and the `restricted` level are on for the
  namespace, and a checksum of each committed checkpoint is verified before a
  resume loads it.

## Test your understanding

1. **A rank is deleted with `kubectl delete pod`. Another is evicted through
   the Eviction API. Which one spends the restart budget?**

    <details><summary>Show answer</summary>

    The plain delete. A plain delete sets no `DisruptionTarget` condition, so the
    child Job's `podFailurePolicy` rule does not match it, and the default
    `RestartJobSet` counts the restart. The eviction gets
    `DisruptionTarget/EvictionByEvictionAPI`, the `FailJob` rule fails the Job with
    the reason `PodFailurePolicy`, and the JobSet rule restarts without counting.
    The lab's counters after two evictions and one plain delete read `restarts` 3
    and `restartsCountTowardsMax` 1.

    </details>

2. **In the lab, a 2 s grace period lost 22 steps. What lost them, and what
   would have cut the loss?**

    <details><summary>Show answer</summary>

    The last committed checkpoint was step 48, and the run had reached step 70 when
    the flush was cut off. The flush needs about 3.6 s here and the Pod had 2 s, so
    it never committed, and `step-000070.partial` was left beside the older
    checkpoint. A grace period longer than one save would have lost nothing, as the
    30 s run did. Saving more often would also have cut the loss, since the
    periodic interval was 40 steps. Young and Daly pick that interval from a write
    time and a failure rate. The lab injects its failures, so it has no failure
    rate to feed the formula, and the example fleet of 2,078 s says nothing about
    this run.

    </details>

3. **What is the `.partial` suffix for?**

    <details><summary>Show answer</summary>

    It marks a save that has not finished. A rank writes into `step-N.partial`,
    and only the rename to `step-N` makes it a checkpoint that a resume may load.
    The lab's killed save left `step-000070.partial` in the run directory, and the
    latest pointer stayed on `step-000048`. The rename also fails if `step-N`
    already exists, which is why the lab removes the old directory first.

    </details>

4. **Why can a TrainJob not carry a per-rank restart rule?**

    <details><summary>Show answer</summary>

    A TrainJob makes one replicated Job, with `parallelism` set to `numNodes`.
    A rule that restarts one rank needs a child Job for that rank, because
    `RestartJob` acts on a child Job, and that action is alpha. The TrainJob spec
    has no `failurePolicy` field, and its `runtimePatches` change only the
    runtime's template. The policy that a TrainJob gets is the one in its runtime.
    A per-rank rule is written in a JobSet you control, with one child Job per
    rank, as the lab's step 15 does.

    </details>

5. **Security. What do the NetworkPolicy and the `restricted` level stop on the
   checkpoint path, and what do they not stop?**

    <details><summary>Show answer</summary>

    They keep other Pods from reaching the ranks over the network, and they stop a
    rank from running as root, from escalating privilege and from writing to its
    root filesystem. They do not check the contents of the checkpoint volume. A
    rank, or anything else that can mount the claim, can write a `step-N`
    directory with crafted shards, and the next resume loads it. Mitigate that
    outside the Pod security settings. Let only the training Pods mount the claim.
    Keep a checksum or a signed manifest for each committed checkpoint and verify
    it before a load. Keep the write access to the runtimes narrow. The lab applies
    the NetworkPolicy and the `restricted` level and runs none of these
    mitigations.

    </details>

6. **The calculator's example fleet shows training goodput of 88.3% at a
   7,200 s interval and 93.4% at 2,078 s. How many points does the longer interval
   lose, and why?**

    <details><summary>Show answer</summary>

    5.1 points (93.4 minus 88.3). The longer interval pays less for checkpoint
    writes (0.8% against 2.9%), but it loses far more to failures (10.8% against
    3.7%). Each failure rewinds to the last checkpoint, so the rework grows with
    the interval. The Young interval balances the two costs.

    </details>

7. **Why did the elastic drill keep rank 0 running when rank 1 was lost, and
   why could it not when rank 0 was lost?**

    <details><summary>Show answer</summary>

    The shape has one child Job per rank and a `RestartJob` rule, so only the
    failed rank's Job is recreated, and the surviving agent re-forms the group at
    one rank and later admits the replacement. Rank 0's agent hosts the c10d store,
    because its machine matches `--rdzv-endpoint`. When rank 0 was lost, rank 1
    could not reach the store and exited with `RendezvousConnectionError`, so both
    Jobs restarted. Under the default `RestartJobSet`, the survivor would have been
    recreated in both cases.

    </details>

## Further reading

- Young, J. W. (1974), "A first order approximation to the optimum checkpoint
  interval", Communications of the ACM 17(9), 530-531. The first-order
  formula for the checkpoint interval.
- Daly, J. T., "A higher order estimate of the optimum checkpoint interval for
  restart dumps", Future Generation Computer Systems 22(3), 303-312, 2006
  (online 2004). This chapter did not open the paper. The formula is taken as
  quoted in Aupy, Robert, Vivien and Zaidouni, "Checkpointing algorithms and
  fault prediction" [aupy]. The paper's headline result is a higher-order
  expression; the first-order form quoted here is the one Aupy et al.
  attribute to Daly.
- Rajbhandari, Rasley, Ruwase and He, "ZeRO: Memory Optimizations Toward
  Training Trillion Parameter Models" [zero]. Section 3.1 gives the 16 bytes
  per parameter of mixed-precision Adam, of which a checkpoint keeps 14.
- Grattafiori et al., "The Llama 3 Herd of Models" [llama3]. Section 3.3.4
  covers effective training time and interruptions.
- The [JobSet failure policy docs][jobset-fp].
- The [Kubeflow Trainer docs][trainer-docs], and the
  [installation guide][trainer-install].
- The [Kueue TrainJob page][kueue-trainjob].
- The [PyTorch elastic docs][torch-elastic] and the
  [DCP docs][dcp].

[aupy]: https://arxiv.org/abs/1302.3752
[constants]: https://github.com/pytorch/pytorch/blob/v2.15.0/torch/distributed/constants.py
[dcp]: https://docs.pytorch.org/docs/2.15/distributed.checkpoint.html
[batch-types]: https://github.com/kubernetes/api/blob/v0.37.0/batch/v1/types.go
[disruptions]: https://kubernetes.io/docs/concepts/workloads/pods/disruptions/#pod-disruption-conditions
[dr]: https://github.com/pytorch/pytorch/blob/v2.15.0/torch/distributed/elastic/rendezvous/dynamic_rendezvous.py
[gp3]: https://docs.aws.amazon.com/ebs/latest/userguide/general-purpose.html
[jobdocs]: https://kubernetes.io/docs/concepts/workloads/controllers/job/
[jobset-features]: https://github.com/kubernetes-sigs/jobset/blob/v0.13.1/pkg/features/features.go
[jobset-concepts]: https://jobset.sigs.k8s.io/docs/concepts/
[jobset-fp]: https://jobset.sigs.k8s.io/docs/tasks/failure_policy/
[jobset-types]: https://github.com/kubernetes-sigs/jobset/blob/v0.13.1/api/jobset/v1alpha2/jobset_types.go
[kueue-021-2]: https://github.com/kubernetes-sigs/kueue/releases/tag/v0.21.2
[kueue-releases]: https://github.com/kubernetes-sigs/kueue/releases
[kueue-trainjob]: https://kueue.sigs.k8s.io/docs/tasks/run/trainjobs/
[llama3]: https://arxiv.org/abs/2407.21783
[migration]: https://trainer.kubeflow.org/en/latest/operator-guides/migration.html
[podfailure-example]: https://github.com/kubernetes-sigs/jobset/blob/v0.13.1/site/static/examples/failure-policy/onjobfailurereasons-present-podfailurepolicy.yaml
[pytorchjob-types]: https://github.com/kubeflow/training-operator/blob/v1.9.4/pkg/apis/kubeflow.org/v1/pytorch_types.go
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50897762717
[state-dict-saver]: https://github.com/pytorch/pytorch/blob/v2.15.0/torch/distributed/checkpoint/state_dict_saver.py
[torch-api]: https://github.com/pytorch/pytorch/blob/v2.15.0/torch/distributed/elastic/agent/server/api.py
[taint-eviction]: https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/#taint-based-evictions
[torch-elastic]: https://docs.pytorch.org/docs/2.15/elastic/run.html
[trainer-docs]: https://trainer.kubeflow.org/en/latest/
[trainer-install]: https://trainer.kubeflow.org/en/latest/operator-guides/installation.html
[trainer-readme]: https://github.com/kubeflow/trainer/blob/v2.4.0/README.md
[trainjob-types]: https://github.com/kubeflow/trainer/blob/v2.4.0/pkg/apis/trainer/v1alpha1/trainjob_types.go
[zero]: https://arxiv.org/abs/1910.02054
