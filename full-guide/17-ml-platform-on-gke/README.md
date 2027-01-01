# Part 17: Running the ML platform on GKE

[Part 12](../12-kubernetes-for-machine-learning/) teaches the ML platform on
Kubernetes: the device-plugin model, Kueue and JobSet, the Kubeflow Training
Operator, KServe, Argo Workflows, and the MLOps maturity ladder. It is 27
chapters and 420,547 words, and it is thorough.

**None of it has been run on a GPU.** Part 17 is where it gets run.

> **This Part is parked.** It holds a plan and no chapters. The rule below
> allows no chapter before its lab has run on a GPU on GKE, and no lab here
> has. A chapter written from documentation instead would be the unexecuted
> text that rule exists to prevent, so none is written here.
>
> The same subjects are taught elsewhere, and each chapter says what ran and
> what it only cites:
>
> - **On CPU and simulators:** Part 12, [12.11][c1211] to [12.28][c1228], is
>   the counterpart. Its labs run on kind and on CPU runners, with simulated
>   engines, stub exporters or a small model on the CPU, and every GPU path in
>   it is cited from upstream and marked not run. The notes under the table
>   below say which chapter stands in for which lab.
> - **On the cloud side, from documentation:**
>   [10.11 GKE operations for engineers who know EKS][c1011] and
>   [10.12 AKS for engineers who know EKS][c1012] teach the managed cluster
>   under the GPUs, with offline labs. They are not GPU chapters. 10.11 does
>   check the GPU node pool in `gpu.tf` under `terraform test`: it scales to
>   zero and carries the `nvidia.com/gpu` taint.

Same rule as [Part 16](../16-gke-in-production-a-to-z/):

> **No chapter is written before its lab has been run, and every command in
> it is pasted from a terminal that executed it.** Each chapter states what
> was run, on which GKE and driver version, what it cost from the billing
> export rather than an estimate, and what did not work first time.

## Prerequisites

**Check GPU quota first, and it may already be enough.** A brand-new project
is often zero, but an established one commonly carries a limit of 1 per
accelerator type per region, which is enough to begin:

```sh
gcloud compute regions describe asia-south1 --format="value(quotas)" | tr ';' '\n' | grep -iE "L4|T4"
```

```
{'limit': 1.0, 'metric': 'NVIDIA_T4_GPUS', 'usage': 0.0}
{'limit': 1.0, 'metric': 'NVIDIA_T4_VWS_GPUS', 'usage': 0.0}
{'limit': 1.0, 'metric': 'PREEMPTIBLE_NVIDIA_T4_GPUS', 'usage': 0.0}
{'limit': 1.0, 'metric': 'PREEMPTIBLE_NVIDIA_T4_VWS_GPUS', 'usage': 0.0}
{'limit': 0.0, 'metric': 'COMMITTED_NVIDIA_T4_GPUS', 'usage': 0.0}
{'limit': 1.0, 'metric': 'NVIDIA_L4_GPUS', 'usage': 0.0}
{'limit': 1.0, 'metric': 'PREEMPTIBLE_NVIDIA_L4_GPUS', 'usage': 0.0}
{'limit': 1.0, 'metric': 'COMMITTED_NVIDIA_L4_GPUS', 'usage': 0.0}
```

**One L4 covers G1, G2, G3, G5, G6 and G7**, six of the eight labs, including
both of the ones that matter most. Do not assume you are blocked before you
have run the query; the failure mode here is waiting days for a quota you
already had.

**Request an increase only for these two**, and ask early because it is a
review that can take days:

- **G4**, multi-node distributed training, needs 2 or more GPUs. With one you
  can still run a two-worker `PyTorchJob` by time-slicing the single GPU or
  putting one worker on CPU. That demonstrates rendezvous and is explicitly
  **not** distributed training across nodes. Keep the distinction; blurring it
  overstates what the lab proved.
- **G8** is more interesting with two nodes, though single-node preemption
  still teaches the lesson.

**A warning about the query itself.** If your gcloud token has expired, the
quota command fails, and with stderr suppressed it returns *empty*, which
reads exactly like "no quota". Both the CLI token and ADC expire in about an
hour. Re-authenticate before believing a negative result:

```sh
gcloud auth login && gcloud auth application-default login
```

**Project and identity.** Run these labs in a **dedicated project on a billing
account you control**, and authenticate as a user with `roles/owner` on it
rather than through a service account key.

The temptation is to reuse whatever service-account key is already lying
around, and it is worth resisting for two reasons that bite in different ways.
A key provisioned for one project cannot create resources in another, so you
silently end up billing the wrong account. And a key scoped for an application
workload should never be granted `compute.admin`: those keys tend to live in
`.env` files across several repositories, and widening one turns every copy
into a credential that can spin up GPUs.

**Infrastructure.**
[`examples/gke/terraform/gpu.tf`](../examples/gke/terraform/gpu.tf), a
separate GPU node pool autoscaled **from zero**, so the pool can exist
permanently and cost nothing until a GPU workload lands. Enable with
`enable_gpu_pool = true`. `gpu_max_nodes` defaults to **1** to match the quota
above; raising it without raising quota produces Pending nodes, not more GPUs.
## The cost warning, which is different in kind from Part 16

An L4 node (`g2-standard-4`, the Terraform default) costs roughly 8 to 9 times
as much as the `e2-standard-2` nodes in Part 16, at Mumbai (asia-south1) list
prices. The habits that were merely good practice there are load-bearing here:

- The pool autoscales to zero. **Verify it actually scaled down** after each
  lab, with `kubectl get nodes` and `gcloud compute instances list`, not by
  assuming.
- `make down` at the end of every session, then `make status` to prove it.
- Spot GPUs are much cheaper and can be reclaimed on 30 seconds notice. That
  is lab G8, not a problem.
- **A forgotten GPU node is the single most expensive mistake available in
  this repository.**

## The chapter and lab plan

Eight labs, each mapping to a Part 12 chapter. Roughly three hours each, and
heavier than Part 16 throughout, because every one of these has a component to
install before it has anything to measure.

| Lab | Part 12 chapter | What you build | What you measure |
|---|---|---|---|
| **G1** | [ch.02 GPUs and accelerators](../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md) | GPU pool up, drivers installed, `nvidia-smi` in a pod, DCGM exporter scraping | That `nvidia.com/gpu` appears as an allocatable extended resource, and that a pod without a toleration never lands |
| **G2** | ch.02 again | **Time-slicing**: one physical L4 shared by several pods via the device plugin config | How many replicas fit, and what happens to latency when they contend. L4 has no MIG, so this is the sharing story |
| **G3** | [ch.03 batch and gang scheduling](../12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md) | **Kueue** with a `ResourceFlavor` and `ClusterQueue` capped below demand, plus **JobSet** | Submit three jobs that need more GPU than the quota allows. Watch two admit and one wait, rather than all three partially placing and deadlocking |
| **G4** | [ch.04 distributed training](../12-kubernetes-for-machine-learning/04-distributed-training.md) | **Kubeflow Training Operator**, a two-worker `PyTorchJob` on a tiny model | Rendezvous actually happening across two pods, and `cleanPodPolicy` behaviour on completion. **This is the closest you will get to distributed training, and it is still not production experience.** Say so |
| **G5** | [ch.06 serving](../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md) | **KServe** `InferenceService` with `scale-to-zero`, then a canary between two model versions | Cold-start latency from zero, and traffic actually splitting by percentage |
| **G6** | ch.06, the heavy one | **vLLM** serving a small LLM. Vary batch size and concurrency under load | **TTFT against throughput.** The central tradeoff in LLM serving, measured by you. Also GPU utilisation while it happens |
| **G7** | [ch.07 pipelines](../12-kubernetes-for-machine-learning/07-ml-pipelines-and-workflows.md) | **Argo Workflows** DAG: train, register the artefact, deploy to KServe | An artefact flowing between steps, and what a failed step does to the DAG |
| **G8** | [ch.08 cost and MLOps](../12-kubernetes-for-machine-learning/08-ml-platform-cost-and-mlops.md) | DCGM metrics into Prometheus. Then **delete a spot GPU node under a running job** | GPU utilisation as a number rather than a feeling, and what preemption does to a training job with and without checkpointing |

What Part 12 now shows on CPU for six of the labs, and what a GPU run would
add. G3 and G7 are unchanged.

- **G1**, drivers, `nvidia-smi` and DCGM: [12.20][c1220-gate] runs a kind
  worker that advertises three stood-in A100s through the fake device plugin
  and joins tainted as unvalidated. A plain Pod stays Pending until the
  untaint, and a gate on an all-reduce threshold passes one run and fails
  another. [Driver delivery][c1220-driver] and the CUDA version matrix are
  read as data. A GPU run adds the driver and toolkit install, `nvidia-smi`
  in a Pod, a device plugin on a real card, and the DCGM exporter reading it.
- **G2**, time-slicing: [12.20's sharing part][c1220-share] shows the plugin
  config (`replicas: 4`), the names a node advertises for time-slicing and MIG,
  Kueue quotas over those names, and what a partition is charged. The
  advertisements are faked. A GPU run adds how many replicas fit, and what
  latency does when they contend. An L4 has no MIG.
- **G4**, the Training Operator and a two-worker job: [12.21][c1221-lab] runs
  a two-rank `TrainJob` under Kubeflow Trainer 2.4.0 with JobSet and Kueue on
  kind, torch on gloo and CPU: a group restart and its budget, a restore on
  one rank, a hung rank and a SIGTERM flush. The Training Operator's
  `PyTorchJob`, which G4 names, is mapped field by field there and not run.
  A GPU run adds NCCL, a collective timeout on a real fabric, and ranks on
  separate nodes.
- **G5**, the KServe canary: [12.18's canary][c1218-canary] shifts 10 then 50
  percent of traffic between two `InferencePool`s of a simulated engine, gated
  on time to first token and 5xx rate, and rolls back a slow canary. KServe is
  not in it. A GPU run adds the `InferenceService`, scale to zero and its
  cold start, and a real engine behind the split.
- **G6**, vLLM under load: [12.13][c1213-sweep] sweeps concurrency on a
  simulated engine to find the queue and the knee, reads the engine's own
  metrics under load, and runs a real vLLM on CPU on a runner
  ([part 6][c1213-cpu]). [12.19][c1219-knee] turns a knee into replicas, GPUs
  and cost per million tokens. A GPU run adds time to first token against
  throughput on an accelerator, GPU utilisation while it happens, and the
  three gaps listed below.
- **G8**, DCGM metrics and spot deletion: [12.24][c1224-gpu] reads GPU
  utilisation from a stub DCGM exporter into Prometheus, and runs a rule
  that fires on a GPU a Pod holds and leaves idle
  ([allocated but idle][c1224-idle]). [12.21][c1221-preempt] preempts a
  `TrainJob` with Kueue (preempted at step 36, resumed at step 30) and uses an
  Eviction API call and a plain delete in place of a spot reclaim
  ([drill 3][c1221-evict]); the reason a node shutdown leaves on a Pod is
  cited, not run. A GPU run adds real DCGM values and profiling fields, and a
  real spot node deleted under a job.

**G6 is the one that matters most**, and if you only do three, do G1, G3 and
G6. G6 is the lab that converts "I know LLM serving is memory-bandwidth-bound
on decode" from something you read into something you measured.

**G3 is the most underrated.** Gang scheduling is the difference between an ML
platform and a cluster with GPUs in it, and almost nobody outside the field
can explain why the default scheduler deadlocks a multi-worker job.

## What Part 12 explains, what it ran, and what is left for G6

Part 12 explains a great deal: MIG and time-slicing, Kueue and JobSet, the
Kubeflow Training Operator and KubeRay, KServe with Triton and TensorRT, the
Kueue fair-sharing and MultiKueue path, vLLM with continuous batching, the KV
cache and quantization, inference autoscaling and routing, and spot and
preemption handling. Explaining a thing is not the same as running it, and
the chapters say which is which:

- [12.03](../12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md)
  installed Kueue and JobSet on kind and ran a two-worker gang. No GPU was
  involved.
- [12.04](../12-kubernetes-for-machine-learning/04-distributed-training.md)
  did not install the Kubeflow Training Operator or KubeRay in its lab. Its
  operator checks were dry runs against a cluster and renders of the pinned
  release, and no training Pod ran. The `RayJob` path is marked not run.
- [12.06](../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md)
  ran the plain Deployment serving path. It checked the KServe schema from
  the release's CRD chart, and it ran no serverless install and no canary.
  The canary is illustrative.
- [12.13](../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md)
  ran a simulated engine under a load sweep, and a real vLLM on CPU on a
  runner. No chapter in Part 12 ran vLLM on a GPU.

Later chapters ran more of this on CPU. [12.21][c1221-lab] ran Kubeflow
Trainer v2 and its `TrainJob`, [12.23][c1223] ran KubeRay with a `RayJob` and
a `RayService`, and [12.18's canary][c1218-canary] split traffic between two
`InferencePool`s. None of them used a GPU.

Everything Part 12 ran, it ran without a GPU, and its GPU paths are cited
from upstream and marked not run. That is the gap Part 17 closes. G4 and G5
are where the Training Operator's `PyTorchJob` and KServe are installed and
run, and G6 is the first time an engine is measured on an accelerator.

Three narrow gaps remain on the serving side, and 12.13 explains each of them
without measuring it on a GPU:

1. **PagedAttention by name.** 12.13 names it and describes the block table.
2. **The KV cache as the binding memory constraint.** 12.13 sizes the cache
   by formula and reads it from a CPU engine's log. G6 reads it from a GPU
   engine under load.
3. **Quantization.** 12.13 describes what it trades. G6 is where you measure
   what it costs in quality and buys in memory and throughput.

All three are serving-side LLM specifics that postdate most of the MLOps
canon. Measure them in G6.

## What this Part is evidence of, and what it is not

**Is:** that you have run a GPU scheduler, shared an accelerator, queued jobs
against a quota, served a model with autoscaling, and measured the serving
tradeoff yourself.

**Is not:** production ML operations, distributed training at scale, or a
multi-node GPU cluster. G4 runs two workers on one node pool with a toy model.
That is a rendezvous demonstration, not distributed training, and describing
it otherwise is the fastest way to lose an ML platform loop.

[c1011]: ../10-cloud-and-managed-kubernetes/11-gke-for-eks-engineers.md
[c1012]: ../10-cloud-and-managed-kubernetes/12-aks-for-eks-engineers.md
[c1211]: ../12-kubernetes-for-machine-learning/11-dynamic-resource-allocation.md
[c1213-sweep]: ../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md#part-2-a-closed-model-sweep-the-queue-and-the-knee
[c1213-cpu]: ../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md#part-6-real-vllm-on-cpu-on-a-runner
[c1218-canary]: ../12-kubernetes-for-machine-learning/18-releasing-and-metering-an-llm-service.md#the-gate-and-a-canary-that-fails-steps-5-to-7
[c1219-knee]: ../12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md#from-a-knee-to-replicas
[c1220-driver]: ../12-kubernetes-for-machine-learning/20-bringing-a-gpu-node-into-service.md#driver-delivery-and-what-a-kernel-update-does
[c1220-gate]: ../12-kubernetes-for-machine-learning/20-bringing-a-gpu-node-into-service.md#acceptance-an-unvalidated-node-takes-no-production-work
[c1220-share]: ../12-kubernetes-for-machine-learning/20-bringing-a-gpu-node-into-service.md#sharing-configured-and-accounted
[c1221-lab]: ../12-kubernetes-for-machine-learning/21-training-that-survives-failure.md#hands-on-a-training-run-that-is-killed-on-purpose
[c1221-preempt]: ../12-kubernetes-for-machine-learning/21-training-that-survives-failure.md#drill-7-kueue-preempts-a-trainjob
[c1221-evict]: ../12-kubernetes-for-machine-learning/21-training-that-survives-failure.md#drill-3-an-eviction-that-does-not-spend-the-budget
[c1223]: ../12-kubernetes-for-machine-learning/23-ray-on-kubernetes.md
[c1224-gpu]: ../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md#gpu-efficiency-busy-is-not-useful
[c1224-idle]: ../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md#allocated-but-idle
[c1228]: ../12-kubernetes-for-machine-learning/28-a-retrieval-service-with-an-evaluation-gate.md
