# 17: Serving a model on several GPUs: memory, parallelism and OOM triage

> A model that does not fit on one card is a placement problem before it is a
> speed problem. Work out what fits, then which split can run on the cards you
> have, then which memory failed when a replica dies.

**Estimated time:** about 45 min read · about 25 min hands-on (Parts A and B
take about 2 minutes of script on a runner, and Part C about 10 minutes)

**Prerequisites:** [12.13][c1213]: the engine's flags and the one-card budget ·
[12.15][c1215]: LeaderWorkerSet and multi-host serving · [12.02][c1202]: GPUs
as extended resources, and MIG · [19.01][c1901]: OOMKilled against Evicted ·
[01.01][c0101]: the baseline every Pod here carries · [05.02][c0502]: the
`restricted` level

**You'll know after this:**

- work out the weights and the KV cache each GPU holds for a named model at a
  tensor-parallel degree, and name the term a change moves
- say which degrees a model accepts, and why the heads must divide
- say which collective tensor parallelism issues per layer, what pipeline
  parallelism hands between stages, and why the first stays inside one node
- read a decode ceiling from memory bandwidth, and say what it leaves out
- tell OOMKilled, a CUDA out-of-memory error and a KV cache that cannot be
  allocated apart by the evidence each leaves
- pick the fix for each, and say when lowering `--gpu-memory-utilization` is
  the wrong one
- say what a multi-GPU replica needs from the platform, and why a memory
  `emptyDir` replaces `hostIPC`

<!-- tags: ml, gpu, inference, vllm, tensor-parallel, pipeline-parallel, kv-cache, oom, memory, mig, parallelism, security -->

## Why this exists

A 70B model needs about 140 GB for its weights at 16 bits per weight. The
Hugging Face Llama 3.1 blog gives 140 GB for 70B in FP16 ([Llama 3.1
blog][hf-llama31]), and the same size holds for BF16 because both use two
bytes per weight. An H100 SXM card has 80 GB of memory ([H100 page][nv-h100]).
One card cannot hold those weights. Two cards hold them with about 20 GB to
spare across both, and that spare memory has to cover the cache that serves
requests, the kernels and the activations. So the first decision is placement:
which cards hold which layers, and how much memory is left on each one.

The chapter asks three questions, in order. Each one assumes the one before it
passed.

1. Does it fit? The memory arithmetic says how many tokens each GPU can cache
   once the weights are loaded.
2. Can the split run? The engine's rules on head counts, layer counts and
   interconnect say whether a split starts at all.
3. Which failure is it? A replica that dies can report one of three different
   out-of-memory failures, and each one points at a different fix.

No GPU ran anywhere in this chapter's lab, so nothing here shows real
tensor-parallel output. Part A is formulas with tests, and runs on any
machine with Python. Part B needs a kind cluster. Part C starts a real vLLM
server on CPU, and was recorded on a runner because it needs about 6 GiB of
free disk. What only a GPU would show is cited from sources and listed under
Cited, not run.

This chapter covers the serving half only: memory, the parallelism rule and
the three out-of-memory failures. The training half of multi-GPU work, and the
cluster network it needs, is neither taught nor run here. Cited, not run lists
it with upstream sources.

The card figures in this chapter come from vendor pages that were checked on
2026-12-16 and were not measured. If a page changes, the chapter's number does
not: the table is dated, and the link is the source to check.

Serving on several GPUs also brings in security questions that a single card
does not raise. A split engine shares memory and devices between processes,
and the GPUs may be shared between tenants. The threats section below lists
those, with the control for each one and the chapter that goes deeper.

## Mental model

Start with the budget for one GPU. The KV cache gets whatever memory the
weights and the overhead did not take:

`KV budget per GPU = capacity x utilisation - weights share - overhead`

Each term is a separate lever, so each one has its own failure.

- **Capacity** is the card's memory. The H100 SXM has 80 GB. The L40S has 48
  GB ([L40S page][nv-l40s]).
- **Utilisation** is the fraction of the card vLLM may use. With its
  extensible KV cache, the default is 1.0. Otherwise the default is 0.92. A
  lower value takes memory away from the cache ([cache.py][vllm-cache]).
- **Weights share** is the part of the weights this GPU holds. Tensor
  parallelism splits each layer across GPUs. Pipeline parallelism splits the
  layers into groups, one group per stage. A GPU holds about the total weights
  divided by the product of the two degrees.
- **Overhead** is what the weight figures leave out. The Llama 3.1 page says
  its numbers exclude "torch reserved space for kernels or CUDA graphs"
  ([Llama 3.1 blog][hf-llama31]). The budget has to reserve that space on each
  GPU.

The KV cache is the other half of the budget. Every cached token costs 2 x
layers x KV heads x head dimension x bytes, summed over the model. For 70B
that is 2 x 80 x 8 x 128 x 2 = 327,680 bytes per token. The layer and KV-head
counts come from the Llama 3 paper ([Llama 3 paper][llama3]), and the head
dimension of 128 is the model dimension of 8192 divided by 64 attention heads.
Tensor parallelism splits the KV heads across GPUs, so each GPU stores a share
of that per-token cost. When the tensor degree is larger than the KV head
count, each KV head is replicated across ranks instead of split. The vLLM code
that handles this is in linear.py at v0.35.0 ([linear.py][vllm-linear]).

A worked example makes the budget concrete. Take 70B on 80 GiB cards at a
utilisation of 0.92, so each card may use 73.6 GiB. The page gives the weights
as 140 GB, which is 130.4 GiB. The tables later in the chapter use 0.90, the
setting 12.13 uses.

- Two GPUs, tensor parallel 2: 130.4 / 2 = 65.2 GiB of weights per card. That
  leaves 8.4 GiB per card before overhead. Whether that is enough depends on
  the overhead you measure and on the context length you need.
- Four GPUs, tensor parallel 4: 130.4 / 4 = 32.6 GiB of weights per card. That
  leaves 41.0 GiB per card before overhead, which is room for a large cache.

The figures are approximate. The 140 GB is the page's number, and 0.92 is the
default without the extensible KV cache (on CUDA it is 1.0). The overhead is
not subtracted here. The arithmetic shows the order of magnitude. The engine's
own startup log gives the real cache size once it runs.

Next, the split has to run at all. These rules come from the engine's source
and the model's config, not from the budget.

- The attention head count must divide by the tensor size. vLLM raises
  "Total number of attention heads (N) must be divisible by tensor parallel
  size (T)" at model.py line 1687 ([model.py][vllm-model]).
- The KV head count must divide by the tensor size, or the tensor size must be
  a multiple of the KV head count, in which case each KV head is replicated
  ([linear.py][vllm-linear]). The Llama 3 paper gives 70B 64 attention heads,
  8 KV heads and 80 layers ([Llama 3 paper][llama3]).
- Tensor parallelism needs fast links between GPUs. The Megatron-LM paper says
  a transformer layer needs "only two all-reduces in the forward path"
  ([Megatron-LM][megatron]), so the forward pass alone runs two collective
  operations per layer.
- Pipeline parallelism is cheaper across the boundary, and vLLM's parallelism
  docs prefer it when the GPUs on a node have no NVLink ([vLLM parallelism
  docs][vllm-parallel]). The L40S is their example, and the NVIDIA page lists
  NVLink as "No" for it ([L40S page][nv-l40s]).

For 70B, tensor sizes 2, 4 and 8 pass both head-count rules, as do 1 and 16
(Part A lists them). Across nodes, the vLLM docs set the tensor size to the
GPUs per node and the pipeline size to the number of nodes ([vLLM parallelism
docs][vllm-parallel]).

The third question is which memory ran out. The cluster gives you three
separate memories to choose from. They are easy to mix up, because a single
"out of memory" line can come from any of them.

- **Host RAM.** The container's memory limit is a cgroup limit. The process
  that loads the weights, tokenises and serves runs inside it. When the
  process goes over the limit, the container is killed, and Kubernetes records
  the status OOMKilled with exit code 137 ([Kubernetes memory
  limits][k8s-memory]). Node-level eviction is a different event, and
  [19.01][c1901] covers it.
- **GPU memory.** Kubernetes does not see it. A GPU is a count under
  `nvidia.com/gpu`, and the GPU scheduling page says GPUs are only supposed to
  be specified in the limits section ([Scheduling GPUs][k8s-gpu]). The
  scheduler places Pods by count. Two cards with 80 GB each and two cards with
  48 GB each both count as two GPUs.
- **The engine's own KV plan.** vLLM works out how many cache blocks fit after
  the weights load. It refuses to start when the max model length cannot be
  served in the cache it has ([kv_cache_planning.py][vllm-kvplan]).

When a replica dies, match the message to the memory first, and then apply the
fix for that memory.

- **OOMKilled** is host RAM. The container hit its limit. Fix the limit, or
  reduce what the loader holds in host memory.
- **`CUDA out of memory`** is GPU memory. A tensor allocation failed on the
  card. The PyTorch allocator reports the memory it allocated and the memory it
  reserved but did not use, and suggests `expandable_segments` when the
  reserved, unused part is large ([PyTorch allocator][pytorch-alloc]).
- **The KV planning error** is the engine's plan. vLLM says the KV cache needed
  to serve one request at the max model length is larger than the cache memory
  available, and that decreasing `max_model_len` reduces what is needed
  ([kv_cache_planning.py][vllm-kvplan]).

Each of the three has a different fix. A larger memory limit does nothing for a
KV planning error, and a smaller `max_model_len` does nothing for an OOMKilled
loader. Read the message before you change a number.

## Threats and controls

The threats below belong to serving on several GPUs. Each row names the control
this chapter teaches and the chapter that goes deeper. The notes under the
table give the detail and the source for each row.

| Threat | Control | Deeper |
|---|---|---|
| Long context fills the shared KV cache | `--max-model-len` | [12.13][c1213] |
| `hostIPC` for shared memory | memory `emptyDir` | [05.02][c0502] |
| `IPC_LOCK` for GPUDirect RDMA | cited, not run | [05.09][c0509] |
| Tenants share one card's memory | MIG, or a whole GPU | [12.02][c1202] |
| Loader hits its host memory limit | size from `memory.peak` | [19.01][c1901] |
| Crash loop hides the first error | read the verdict line | [12.13][c1213] |

1. **An oversized context fills the KV cache that every request shares.** Set
   `--max-model-len` to the longest context the service serves, cap the same
   value at the gateway ([12.13][c1213]), and leave
   `VLLM_ALLOW_LONG_MAX_MODEL_LEN` unset. vLLM refuses a length above the
   model's derived length unless that variable is set, and its own warning
   says to use it "with extreme caution" ([model.py][vllm-maxlen]).
2. **A Pod sets `hostIPC: true`, or the engine asks for `--ipc=host`, to share
   memory between processes.** The Baseline level refuses it, because
   `hostIPC` must be unset or false ([Pod Security Standards][pss]). Give the
   engine a memory-backed `emptyDir` at `/dev/shm` instead. The vLLM
   parallelism docs show that form in their GPUDirect RDMA section ([vLLM RDMA
   example][vllm-parallel]). The volume is charged to the Pod's memory, so it
   takes a `sizeLimit`, and Part C mounts one at 1Gi.
3. **A GPUDirect RDMA Pod adds the `IPC_LOCK` capability.** It is not in the
   Baseline level's allowed capabilities, so Baseline refuses it ([Pod
   Security Standards][pss]). This chapter cites that example and does not run
   it. A workload that needs the capability needs a `privileged` namespace,
   which takes a registry entry with a reason and an expiry, as [05.09][c0509]
   sets out.
4. **Tenants share one card, and nothing separates their memory.**
   Kubernetes sees a count of GPUs, not their memory ([Scheduling
   GPUs][k8s-gpu]), so isolation of memory comes from MIG, which splits the
   card into instances with their own memory. On an H100 80GB the profiles run
   from `1g.10gb`, seven of them, up to `7g.80gb` ([MIG profiles][mig]).
   [12.02][c1202] owns MIG and [12.16][c1216] owns sharing a fleet.
5. **A loader stages the checkpoint in host memory, and the cgroup limit kills
   it while the GPU sits idle.** Size the loader's memory limit from the
   `memory.peak` the loader measures, not from the size of the weights on
   disk. Part B shows the kill and the measurement. [19.01][c1901] owns the
   difference between this kill and an eviction.
6. **A crash-looping replica hides its first error behind the restart count
   and the current status.** Read the verdict line the engine prints before it
   exits, from the previous container's log, and match it to one of the three
   failures above. Part C shows that line.

None of these rows is about speed. Each one is a way a memory limit or a shared
device lets one workload hurt another, or a way the cause of a failure gets
hidden.

## Diagrams

The first diagram shows one layer of a 70B model split across four GPUs with
tensor parallelism. The second shows where each split runs when the model
spans two nodes.

### A model on four GPUs: weights, KV heads and the all-reduce (ASCII)

The 70B model has 80 layers, 64 attention heads and 8 key/value heads (Table 3
of the [Llama 3 paper][llama3]). With tensor parallelism across four GPUs,
each GPU keeps 16 query heads (64 / 4), 2 key/value heads (8 / 4) and a
quarter of each sharded weight matrix, in every layer. After each sharded
block the four GPUs sum their partial results with an all-reduce, so every GPU
ends up with the full hidden state.

```text
  +-----------+   +-----------+   +-----------+   +-----------+
  | 16 query  |   | 16 query  |   | 16 query  |   | 16 query  |
  | heads     |   | heads     |   | heads     |   | heads     |
  | 2 KV      |   | 2 KV      |   | 2 KV      |   | 2 KV      |
  | heads     |   | heads     |   | heads     |   | heads     |
  | 1/4 of    |   | 1/4 of    |   | 1/4 of    |   | 1/4 of    |
  | weights   |   | weights   |   | weights   |   | weights   |
  +-----------+   +-----------+   +-----------+   +-----------+
        |               |               |               |
        +---------------+---------------+---------------+
                                |
                all-reduce: sum the partial results;
                every GPU then holds the full hidden state
```

Each layer runs two all-reduces, one after attention and one after the MLP.
With 80 layers, that is 160 all-reduces in each decode step.

### Where tensor and pipeline parallelism run (Mermaid)

vLLM sets the two sizes from the hardware. `tensor_parallel_size` is the
number of GPUs per node, and `pipeline_parallel_size` is the number of nodes.
Its example is two nodes of 8 GPUs each, which gives tensor 8 and pipeline 2
([vLLM parallelism docs][vllm-parallel]).

```mermaid
flowchart TB
  subgraph node0["Node 0: 8 GPUs, one tensor-parallel group"]
    a["GPUs 0 to 7<br/>one range of layers"]
  end
  subgraph node1["Node 1: 8 GPUs, one tensor-parallel group"]
    b["GPUs 0 to 7<br/>the next range of layers"]
  end
  a -- "hidden states, point-to-point" --> b
```

All-reduces stay inside each node's box. Only the single arrow between the
boxes crosses the network.

## Parallelism for serving: what each split sends

Serving runs only the forward pass. Tensor parallelism shards every layer.
Pipeline parallelism splits the model along its layers into stages. The vLLM
docs say pipeline parallelism "splits the model along layers and supports
uneven splits" ([parallelism docs][vllm-parallel]). [12.13][c1213] covers the
one-card arithmetic that the sizes below build on.

| Split | Shards | Sent per decode step | Runs |
|---|---|---|---|
| Tensor | every layer | two all-reduces per layer | inside one node |
| Pipeline | layers in stages | one hand-off per boundary | can span nodes |

Step 2 of the lab, below, checks which tensor-parallel degrees a model
accepts. Step 7 counts what the two splits put on a link in one decode step,
payload only. The transcript calls the calculator as `$calc`, which is the
lab's `serving_calc.py`:

```bash
$calc wire llama-3.1-70b --batch 32 --pp 2
```

<!-- gate: output -->
```text
llama-3.1-70b, batch 32, bf16 activations
  tensor parallel: 160 all-reduces per step, 83.9 MB of messages
  pipeline parallel, 2 stages: 0.52 MB handed over per step
  payload over NVLink (H100 SXM)   0.093 ms (tensor),  0.001 ms (pipeline)
  payload over PCIe Gen5           0.655 ms (tensor),  0.004 ms (pipeline)
  payload over 400 Gb/s NIC        1.678 ms (tensor),  0.010 ms (pipeline)
```

The NVLink and PCIe figures are the vendor's bidirectional totals, and the NIC
figure is one direction, so the three rows are not like for like. PCIe is
flattered by about 2x against the NIC.

These times are a floor. Each one is the payload divided by the link's
bandwidth, so they leave out the ring factor of the all-reduce, the latency of
each message and contention on the link. Real time is higher. The floor is
still useful for comparing the two splits, because it sets the minimum cost
that the link cannot avoid.

### Tensor parallelism: two all-reduces per layer

The Megatron-LM paper says a transformer layer needs "only two all-reduces in
the forward path": one after the self-attention block and one after the MLP
(section 3 of [arXiv:1909.08053][megatron]). Serving runs only the forward
path, so each layer costs two all-reduces.

vLLM says its implementation "includes Megatron-LM's tensor parallel
algorithm" ([parallelism_scaling.md at v0.35.0][vllm-parallel]).

For the 70B model, 2 x 80 layers gives 160 all-reduces per decode step.

Each all-reduce combines one activation tensor. In decode each sequence adds
one token, so the tensor has batch x hidden values. The calculator uses batch
32, a hidden size of 8192 (Table 3 of the Llama 3 paper) and bf16, which is 2
bytes per value:

```text
32 x 8192 x 2 bytes     = 524,288 bytes per all-reduce
160 x 524,288 bytes     = 83,886,080 bytes per decode step, shown as 83.9 MB
```

That is the 83.9 MB in the output above.

### Pipeline parallelism: one hand-off per boundary

Pipeline parallelism "features cheaper point-to-point communication". The
PTD-P paper says that between consecutive stages the data is b x s x h values
per microbatch (section 3.2 of [arXiv:2104.04473][ptd-p]). In decode s is 1,
so each hand-off is batch x hidden values.

With `--pp 2` there is one stage boundary. One hand-off of 32 x 8192 x 2 bytes
is 0.52 MB per step, the figure in the output. The tensor split moves 83.9 MB
over the same step, about 160 times as much. The pipeline split makes one
transfer per boundary, where the tensor split makes 160 per step. The
trade-off is latency. The vLLM preemption guidance warns that raising
`pipeline_parallel_size` "may cause latency penalties" ([optimization.md at
v0.35.0][vllm-opt]).

### Why the first stays inside a node and the second can cross nodes

The PTD-P paper's first takeaway says that "tensor model parallelism should
generally be used up to degree g when using g-GPU servers, and then pipeline
model parallelism can be used to scale up to larger models across servers"
(section 3.2 of [arXiv:2104.04473][ptd-p]).

vLLM's page says what tensor parallelism needs when it does cross nodes:
"Efficient tensor parallelism requires fast internode communication,
preferably through high-speed network adapters such as InfiniBand"
([parallelism docs][vllm-parallel]). The same page's InfiniBand setup adds
`--privileged`, which no Pod Security level below privileged admits; this
chapter does not run it. Its common practice is the split above:
tensor parallel size equal to the GPUs in a node, pipeline parallel size equal
to the number of nodes.

Pipeline parallelism is the better choice when the GPUs in a node have no
NVLink. The vLLM page uses the L40S as its example. The table gives the
figures from the vendor pages, as read on 2026-12-16.

| GPU | Memory | Memory bandwidth | NVLink |
|---|---|---|---|
| [H100 SXM][nv-h100] | 80GB | 3.35 TB/s | 900 GB/s |
| [H100 NVL][nv-h100] | 94GB | 3.9 TB/s | 600 GB/s |
| [H200 SXM][nv-h200] | 141GB | 4.8 TB/s | 900 GB/s (preliminary) |
| [A100 80GB SXM][nv-a100] | 80GB HBM2e | 2,039 GB/s | 600 GB/s |
| [L40S][nv-l40s] | 48GB | 864 GB/s | No |

The floor in the output uses 50 GB/s for the network. The [ConnectX-7
adapter][nv-cx7] is rated at 400 Gb/s, and 400 Gb/s divided by 8 bits per byte
is 50 GB/s. Across nodes the link is that network, which is far slower than
NVLink. That is why the tensor split stays inside the node.

### What the platform must give a replica

Keep every tensor-parallel rank of a replica on one node, unless the network
between nodes is InfiniBand-class. Request the node's GPUs in one limit, so
the scheduler places the Pod only on a node with that many free GPUs. This
fragment shows only that limit. It is not applied on its own.

```yaml
    resources:
      limits:
        nvidia.com/gpu: 8   # all GPUs of the node, here an 8-GPU node
```

Kubernetes names GPUs as a count of an extended resource. GPUs are "only
supposed to be specified in the limits section" ([Scheduling GPUs][k8s-gpu]).

The node's interconnect, the NVLink or PCIe path between its GPUs, should be
checked before a replica runs there. Chapter [12.20][c1220] builds the
acceptance gate for a node and cites the real suite (`dcgmi diag`,
`nvbandwidth` and `nccl-tests`) that would show whether the GPUs reach each
other at NVLink speed. Reading the topology with `nvidia-smi topo -m` is cited
in this chapter and was not run.

A replica that spans nodes is a group of Pods. LeaderWorkerSet owns that
group. See [12.15][c1215] for how it is built, and this chapter does not
repeat it.

The process model depends on the scope. For serving on one node, vLLM uses
native Python multiprocessing. For serving across nodes, vLLM uses Ray by
default ([parallelism_scaling.md at v0.35.0][vllm-parallel]).

The upstream vLLM example for GPUDirect RDMA mounts `/dev/shm` as an
`emptyDir` with `medium: Memory`. A replica that needs shared memory between
its processes gets the same volume:

```yaml
    containers:
      - name: vllm
        volumeMounts:
          - name: dshm
            mountPath: /dev/shm
    volumes:
      - name: dshm
        emptyDir:
          medium: Memory
```

This fragment is not applied on its own. The Kubernetes docs say that with
`medium: Memory` Kubernetes mounts a tmpfs, and that "files you write count
against the memory limit of the container that wrote them" ([volume
types][k8s-emptydir]). So the shared memory is charged to the container's
memory limit. A limit sized for the model alone does not cover it, and the
limit has to leave room for this space as well.

The same upstream RDMA example adds the `IPC_LOCK` capability to the Pod
(GPUDirect RDMA section of the [parallelism docs][vllm-parallel]). The allowed
capabilities of the [Pod Security Standards Baseline][pss] do not include
`IPC_LOCK`, and this chapter does not add it. [05.02][c0502] covers the
baseline and the `restricted` level. The RDMA side of a Pod is out of scope
here. This section cites the upstream example and does not run it.

Nothing in this section ran NCCL or measured an NVLink link. The numbers are
payload floors from the calculator and from vendor pages. They are not
measured throughput.

## Memory per GPU

[12.13][c1213] ran a model on one card. This section keeps that arithmetic and
changes what one GPU holds. When the weights are split across GPUs, each card
carries a share of the weights and a share of the KV cache. The question
becomes how much cache is left on each card once its share of the weights is
in place.

The KV cache formula is the one from 12.13. Per token, the cache takes

```text
2 x layers x KV heads x head dim x bytes
```

Under tensor parallelism, a GPU keeps only some of the KV heads, so the
per-GPU figure depends on the degree. Which degrees are valid is covered in
the KV heads section below.

Each GPU has a budget for the cache:

```text
budget = capacity x utilisation - weights - overhead
```

Capacity is the card's memory. Utilisation is the share of it that you give
the engine, as in 12.13. Weights are the part of the parameters that one GPU
holds. Overhead is everything else the engine needs on the card, such as the
torch reserved space for kernels or CUDA graphs. The weight figures in the
Hugging Face post leave that space out. You cannot compute overhead from the
model, so measure it on your card with the engine running.

The calculator's default overhead is 0. That makes its cache figures the most
a card could hold. The real cache is smaller by the overhead you measure. The
same default makes its memory requirements the least a deployment needs, so
treat its answers as bounds, not as predictions.

In the lab, `$calc` is the calculator and `$CALCDIR` is the folder that holds
its tests. Set them like this, from the `full-guide/` folder of the
repository, because both paths start there:

```bash
CALCDIR=examples/serving-calc
calc="python3 -I $CALCDIR/serving_calc.py"
```

Before any figure below is used, step 1 runs the calculators' 25 unit tests.
Most reproduce a published figure, and the rest check invariants. Part A of
the hands-on section lists them and shows the run. The output blocks below are
quoted from the Runner recording of `labs/12-17.sh`, steps 2 to 7, and each
says which step it is.

The weight figures come from the [Llama 3.1 post on Hugging Face][hf-llama31].
The post gives weights only. The 70B model is 140 GB in FP16, 70 GB in FP8 and
35 GB in INT4. The 405B model is 810 GB, 405 GB and 203 GB. The post's figures
exclude the torch reserved space.

These are decimal gigabytes. The tables in this section use GiB, so 140 GB
is 130.39 GiB. The arithmetic is 140 x 10^9 bytes divided by 2^30 bytes per
GiB. The card's "80GB" is taken as 80 GiB, and `nvidia-smi` shows a little
less on a real H100 (about 79.6 GiB), so every "left for the KV cache" figure
here is slightly optimistic. That is one more reason to treat them as floors.

### Weights over the degree

Take Llama 3.1 70B in BF16 on 80 GiB cards. With utilisation at 0.9, each
card has a budget of 72 GiB. Step 3 runs the calculator at four tensor
parallel degrees:

```bash
for t in 1 2 4 8; do echo "tp=$t"; $calc report llama-3.1-70b --tp $t | sed -n '3,7p'; done
```

<!-- gate: output -->
```text
tp=1
  weights per GPU          130.39 GiB
  KV bytes per token/GPU   327680
  left for the KV cache      0.00 GiB per GPU
  tokens in the cache           0  (0.0 sequences of 8192)
  serves max-model-len   NO
tp=2
  weights per GPU           65.19 GiB
  KV bytes per token/GPU   163840
  left for the KV cache      6.81 GiB per GPU
  tokens in the cache       44613  (5.4 sequences of 8192)
  serves max-model-len   yes
tp=4
  weights per GPU           32.60 GiB
  KV bytes per token/GPU    81920
  left for the KV cache     39.40 GiB per GPU
  tokens in the cache      516472  (63.0 sequences of 8192)
  serves max-model-len   yes
tp=8
  weights per GPU           16.30 GiB
  KV bytes per token/GPU    40960
  left for the KV cache     55.70 GiB per GPU
  tokens in the cache     1460190  (178.2 sequences of 8192)
  serves max-model-len   yes
```

At tp=1 the weights alone are 130.39 GiB. That is more than the 72 GiB
budget, so nothing is left for the cache and the model cannot serve its
maximum length on one card.

At tp=2 each card holds 65.19 GiB of weights. That leaves 6.81 GiB, enough
for 44,613 tokens, which is 5.4 sequences of 8,192 tokens.

At tp=4 the weights drop to 32.60 GiB per card. The cache gets 39.40 GiB and
holds 516,472 tokens, or 63.0 sequences of 8,192.

At tp=8 each card holds 16.30 GiB of weights. The cache gets 55.70 GiB and
holds 1,460,190 tokens, or 178.2 sequences of 8,192.

Look at the last two rows. Going from tp=4 to tp=8 halves the weight share,
from 32.60 GiB to 16.30 GiB. The cache grows by much more than a factor of
two, from 516,472 tokens to 1,460,190. The cache is the remainder of the
budget, so every GiB the weights give up goes to the cache. The KV bytes per
token also halve, because each card holds fewer KV heads.

Weights are the first thing tensor parallelism buys. The next section shows
where the gain flattens, and that the point depends on the KV heads.

### KV heads and the tensor-parallel rule

A degree is valid for a model when two conditions hold. Here is the rule in one
function, the only place it appears in this chapter. It is
`tensor_parallel_is_valid` in `serving_calc.py`, with its docstring left out:

```python
def tensor_parallel_is_valid(num_attention_heads, num_kv_heads, tp):
    if tp < 1:
        return False, "degree must be at least 1"
    if num_attention_heads % tp:
        return False, f"{num_attention_heads} attention heads are not divisible by {tp}"
    if tp >= num_kv_heads:
        if tp % num_kv_heads:
            return False, f"{tp} is not a multiple of the {num_kv_heads} KV heads"
        if tp == num_kv_heads:
            return True, "one KV head per rank"
        return True, f"each KV head is replicated on {tp // num_kv_heads} ranks"
    if num_kv_heads % tp:
        return False, f"{num_kv_heads} KV heads are not divisible by {tp}"
    return True, f"{num_kv_heads // tp} KV heads per rank"
```

It returns whether the degree is valid and the reason. The degree must divide
the attention heads. Then either the degree is below the KV heads and divides
them, so each rank keeps a share, or it is at least the KV heads and is a
multiple of them, so each KV head is replicated on `tp / num_kv_heads` ranks.

vLLM enforces the first condition in its model config. At v0.35.0 the check is
at [vllm/config/model.py line 1687][vllm-model]. It raises "Total number of
attention heads (N) must be divisible by tensor parallel size (T)."

The second condition sits in the linear layers. At v0.35.0 the code is at
[vllm/model_executor/layers/linear.py line 1150][vllm-linear]. When the degree
is at least the number of KV heads, each rank keeps one KV head and the
replica count is the degree divided by the KV heads. Otherwise the KV heads
are divided by the degree. Both cases call a `divide` helper that asserts
exact division, at [vllm/distributed/utils.py lines 143 to
147][x-vllm-distributed-utils-p].

Two published failures show the first condition at work. In [vLLM discussion
1041][x-vllm-discussion-1041], falcon-7b has 71 attention heads, so tp=2
cannot divide them. In [vLLM issue 4232][x-vllm-issue-4232], Qwen1.5-32B has
40 attention heads, and tp=6 does not divide 40.

Step 2 runs the rule against two models. It asks for the valid degrees of
Qwen2.5-7B, which has 28 attention heads and 4 KV heads, and of Llama 3.1 70B,
which has 64 attention heads and 8 KV heads:

```bash
$calc tp qwen2.5-7b --limit 8
$calc tp llama-3.1-70b --limit 16 | grep -v refused
```

<!-- gate: output -->
```text
qwen2.5-7b: 28 attention heads, 4 KV heads
  tp=1  ok      4 KV heads per rank
  tp=2  ok      2 KV heads per rank
  tp=3  refused 28 attention heads are not divisible by 3
  tp=4  ok      one KV head per rank
  tp=5  refused 28 attention heads are not divisible by 5
  tp=6  refused 28 attention heads are not divisible by 6
  tp=7  refused 7 is not a multiple of the 4 KV heads
  tp=8  refused 28 attention heads are not divisible by 8
llama-3.1-70b: 64 attention heads, 8 KV heads
  tp=1  ok      8 KV heads per rank
  tp=2  ok      4 KV heads per rank
  tp=4  ok      2 KV heads per rank
  tp=8  ok      one KV head per rank
  tp=16 ok      each KV head is replicated on 2 ranks
```

Qwen2.5-7B accepts 1, 2 and 4. The degree 7 divides its 28 attention heads,
so the first condition passes. The second condition fails: 4 KV heads cannot
be split seven ways, and 7 is not a multiple of 4 for replication. The
calculator says so in its refusal, "7 is not a multiple of the 4 KV heads".

Within the limit of 16 that the lab asks about, Llama 3.1 70B accepts 1, 2, 4,
8 and 16. At 16 the 8 KV heads are each replicated on two ranks.

Past the point where the degree reaches the number of KV heads, the cache
per GPU stops shrinking. At tp=8 each rank keeps one KV head of the 70B
model, which is 40,960 bytes per token in the step 3 output above. At tp=16
each rank still keeps one KV head, so the per-GPU figure does not change.
The copies of each KV head are spread over more ranks, and no single card
holds less of it.

So past the KV heads, the bytes per token on each GPU stop falling, and an
extra GPU adds cache room only through the weights it frees. That still counts
for something. Doubling the 70B model from 8 to 16 GPUs takes the weights from
16.30 to 8.15 GiB per card, and the cache from 1,460,190 to 1,673,813 tokens,
about 15% more, for twice the hardware and with each KV head stored on two
ranks. That is a poor trade next to the step from 4 to 8, which nearly tripled
the cache. For a model with few KV heads, add replicas before you add ranks.

### KV cache per GPU, and what is left

The next two runs use the same calculator, first on the 12.13 card and then
on a larger model.

The first run, step 4, is the bridge from 12.13. It uses a 24 GiB GPU at
utilisation 0.90, with Qwen2.5-7B and a maximum length of 32,768 tokens:

```bash
$calc report qwen2.5-7b --gpu-gib 24 --max-model-len 32768 | sed -n '3,6p'
```

<!-- gate: output -->
```text
  weights per GPU           14.19 GiB
  KV bytes per token/GPU    57344
  left for the KV cache      7.41 GiB per GPU
  tokens in the cache      138839  (4.2 sequences of 32768)
```

The 7.41 GiB and the 138,839 tokens are the same figures 12.13 reports. The
per-token bytes, 57,344, come from the same formula: 2 x 28 layers x 4 KV
heads x 128 head dim x 2 bytes. Nothing in the formula changed. This section
changes the number of cards that share the model.

The second run, step 5, is the 405B model on one node of eight cards. It
compares FP8 on tp=8 with BF16 on tp=8, and BF16 on tp=8 with pp=2:

```bash
echo "FP8, tp=8"; $calc report llama-3.1-405b --dtype fp8 --tp 8 | sed -n '3,7p'
echo "BF16, tp=8"; $calc report llama-3.1-405b --tp 8 | sed -n '3,7p'
echo "BF16, tp=8 x pp=2"; $calc report llama-3.1-405b --tp 8 --pp 2 | sed -n '3,7p'
```

<!-- gate: output -->
```text
FP8, tp=8
  weights per GPU           47.15 GiB
  KV bytes per token/GPU    64512
  left for the KV cache     24.85 GiB per GPU
  tokens in the cache      413634  (50.5 sequences of 8192)
  serves max-model-len   yes
BF16, tp=8
  weights per GPU           94.30 GiB
  KV bytes per token/GPU    64512
  left for the KV cache      0.00 GiB per GPU
  tokens in the cache           0  (0.0 sequences of 8192)
  serves max-model-len   NO
BF16, tp=8 x pp=2
  weights per GPU           47.15 GiB
  KV bytes per token/GPU    32256
  left for the KV cache     24.85 GiB per GPU
  tokens in the cache      827269  (101.0 sequences of 8192)
  serves max-model-len   yes
```

FP8 on tp=8 puts 47.15 GiB of weights on each 80 GiB card. That leaves 24.85
GiB for the cache, enough for 413,634 tokens.

BF16 on tp=8 puts 94.30 GiB of weights on each card. That is more than the
80 GiB card holds, so the model does not fit on one node in BF16.

BF16 on tp=8 with pp=2 splits the 126 layers across two stages. Each card
holds 47.15 GiB of weights, the same as the FP8 row. The KV bytes per token
per GPU halve from 64,512 to 32,256, because each stage holds half the
layers. The cache then holds 827,269 tokens.

The 64,512 bytes per token is 2 x 126 layers x 1 KV head x 128 head dim x 2
bytes, since tp=8 leaves one KV head per card. It is the same in the FP8 and
BF16 rows, because the calculator keeps the cache in BF16 whatever the weight
dtype. That is the point 12.13 makes: quantising the weights shrinks the
weights, not the cache.

The Hugging Face page gives a 405B KV row of 123.05 GB at 128k tokens. The
formula gives 516,096 bytes per token for this shape, which is 61.5 GiB at
128,000 tokens. The page's figure is twice that, and a comment on the page
asks whether it is FP32. This chapter does not use that row
([source][hf-llama31]).

Pipeline parallelism is the other way to cut the per-card share. It splits
the model along its layers, so each stage holds some of the layers in full.
vLLM's optimization page warns that raising `pipeline_parallel_size` "may
cause latency penalties" ([optimization.md][vllm-opt]), and this section does
not measure that cost. The pointers at the end cover what the splits do to
preemption.

### The decode ceiling

Each decode step reads the parameters once and the KV cache for every sequence
in the batch. The [JAX Scaling Book inference page][jax], dated 2025-02-04,
gives a lower bound on the time for one step:

```text
time per step >= (batch x KV size + parameter size) / total memory bandwidth
```

The page's practice problem is a 30B dense model in int8 on 16 TPU v5e chips,
with 8.2e11 bytes per second of bandwidth per chip. It has 100 kB of KV cache
per token, a context of 8,192 tokens and a batch of 4. The page gives about
2.5 ms per step. The same arithmetic, (4 x 819.2e6 + 30e9) / (16 x 8.2e11),
gives 2.54 ms.

Step 6 applies the same formula to 70B in BF16, at batch 1 and 8,192 tokens
of context. It runs on H100 SXM cards at tp=2, 4 and 8, and on one A100 80GB
SXM setup at tp=8:

```bash
for t in 2 4 8; do echo "70B BF16, H100 SXM, tp=$t"; $calc report llama-3.1-70b --tp $t | tail -1; done
echo "70B BF16, A100 80GB SXM, tp=8"; $calc report llama-3.1-70b --tp 8 --gpu "A100 80GB SXM" | tail -1
```

<!-- gate: output -->
```text
70B BF16, H100 SXM, tp=2
  decode ceiling, batch 1, context 8192: 21.30 ms/step, 47 tokens/s per sequence, 47 in total
70B BF16, H100 SXM, tp=4
  decode ceiling, batch 1, context 8192: 10.65 ms/step, 94 tokens/s per sequence, 94 in total
70B BF16, H100 SXM, tp=8
  decode ceiling, batch 1, context 8192: 5.32 ms/step, 188 tokens/s per sequence, 188 in total
70B BF16, A100 80GB SXM, tp=8
  decode ceiling, batch 1, context 8192: 8.75 ms/step, 114 tokens/s per sequence, 114 in total
```

Here is the H100 tp=2 row by hand. The parameters are 140 GB. The cache for
one 8,192-token sequence is 327,680 bytes per token times 8,192 tokens, about
2.68 GB. The two H100 cards offer 2 x 3.35 TB/s. The step takes about 142.7 GB
divided by 6.7 TB/s, or 21.30 ms. That gives about 47 tokens per second for
the one sequence.

Each doubling of the tensor-parallel degree halves the step time, because the
bytes are read in parallel. Pipeline stages do not do this for one sequence:
the stages run one after another, so a second stage adds no memory bandwidth
to the step, and the calculator divides the bandwidth by the tensor-parallel
degree only. The A100 row uses 2,039 GB/s per card, so the same eight-way
split on A100 takes 8.75 ms, against 5.32 ms on H100.

The formula is a lower bound on step time. It counts the bytes read per step
and nothing else. It leaves out the 160 all-reduces a 70B model runs per step,
two per layer on its 80 layers, as in the forward path of the [Megatron-LM
paper][megatron]. It leaves out kernel launches and the compute itself. Real
steps take longer than these numbers.

### Prefill, chunked prefill and preemption (pointers)

Decode is limited by memory bandwidth, and prefill is not. The [NVIDIA
inference guide][nvidia-inference], published 2023-11-17, says that prefill
"effectively saturates GPU utilization". It calls decode "a memory-bound
operation". So the ceiling above governs decode, the steps after the prompt is
processed.

Two scheduler topics belong to 12.13 and to the engine's own docs. Chunked
prefill is on by default in vLLM's V1 engine and gives decode requests
priority. Preemption by recompute is what V1 does when the KV cache runs out.
Read both in 12.13 and in vLLM's [optimization page at v0.35.0][vllm-opt].

The same page has a warning about preemption. It says to "Increase
gpu_memory_utilization or tensor_parallel_size to provide more KV cache
memory". Raising the degree preempts less, because the weights take less of
each card and leave more for the cache. The page also says tensor parallelism
"may cause excessive synchronization overhead", so the degree is a trade-off
and not a free fix.

Quantisation is the other lever, and it works on the weights only. The FP8 row
above showed that. The cache is a separate budget, and 12.13 covers what
changes it.

Fleet planning, chapter [12.19][c1219], reuses the rule
for valid degrees and the figures in this section.

## Three failures that all say out of memory

A model server on GPUs can stop with the words "out of memory" in three
places. Each comes from a different memory, and the fix for one can make
another worse. Sort the failure before you change anything.

- **Host RAM.** The kernel stops the container for going past its memory
  limit. The process gets no chance to print an error.
- **GPU memory, mid-run.** A PyTorch process asks the GPU for more VRAM than
  is free. The process raises an error and exits.
- **KV cache, at start.** The engine works out how much memory its KV cache
  needs for the context length you asked for. If the budget is short, it
  refuses to start and never serves a request.

The first failure is run in this chapter's lab, on the cluster. The third is
run in Part C, on a CPU stand-in: vLLM on CPU, with the cache set by
`--kv-cache-memory-bytes`. Part C proves the sizing check, the log line and
the exit status. It does not prove CUDA behaviour. The second failure is cited
from the PyTorch source and is not run here.

### The triage table

| What ran out | Evidence | Fix |
|---|---|---|
| Host RAM (cgroup) | `OOMKilled`, exit 137 | raise `limits.memory` |
| GPU memory (process) | `CUDA out of memory` | less work, or more VRAM |
| KV cache (engine) | `Error`, exit 1, "KV cache is needed" | the ladder below |

Where to see each, and what each is not:

- **Host RAM.** The Pod status, in `lastState`: `reason` OOMKilled and
  `exitCode` 137. It is not GPU memory, and the GPU may be idle. The fix is a
  higher `limits.memory`, from the measured peak.
- **GPU memory, inside the process.** The container log, mid-run, with
  `CUDA out of memory. Tried to allocate`. It is not a kill by the kernel, so
  expect reason `Error` and a non-zero exit code, which this chapter does not
  show. The fix is the allocator hint, then less work or more VRAM.
- **KV cache, at engine start.** The Pod status and the log, before the first
  request, with `To serve at least one request with the model's max seq len`.
  It is not a kill either: the reason is `Error`, the exit code is 1, and the
  engine never served. The fix is a lower `--max-model-len`, then the ladder
  below.

The first is the one Part B runs. The second is cited from PyTorch source. The
third is the Part C run. The "not" half matters because all three look alike
in `kubectl get pod`: each shows a Pod that is not running, and each has a log
or a status that mentions memory.

Four checks separate them. The first three are commands from the lab, run
against the failed Pod with `NS` set to the lab's namespace. `podmem` is the
lab script's own function: it finds the Pod's cgroup on the node and prints
`memory.max`, `memory.peak` and the `oom_kill` count.

```bash
kubectl -n "$NS" logs load-small --previous
kubectl -n "$NS" get pod load-small -o json | jq -c '.status.containerStatuses[0] | {restartCount, lastState: (.lastState.terminated | {reason, exitCode})}'
podmem load-small
```

The `jq` line reads the last termination of the container: its reason and its
exit code. Reason `OOMKilled` with exit 137 means the kernel killed the
process for going over its cgroup limit. Reason `Error` with another code
means the process ended itself. The `--previous` log shows what the process
printed before it ended, if the node still has it. Run it first: once the
container restarts, the kubelet can remove the dead one, and then the log is
gone or `kubectl` shows an `unable to retrieve container logs` line in its
place. `podmem` shows whether the kernel counted a kill.

The fourth check is a metric. Query `DCGM_FI_DEV_FB_USED_BYTES` for the
framebuffer bytes in use on the card. [12.12][c1212] lists it in place of the
MiB metric `DCGM_FI_DEV_FB_USED`, which that chapter says was replaced. Use it
for row two, where the question is whether the card was full.

Read the exit code first. Reason `OOMKilled` with exit 137 is the cheapest way
to tell host RAM from an engine or process failure. With several rank
processes in one container, though, the exit code alone can mislead, because it
depends on which process dies first. Read the log too: it names the memory. The
Pod events do not separate the cases, as the OOMKilled section shows.

### OOMKilled: the host memory limit

The Kubernetes docs describe this case: a container over its memory limit
becomes a candidate for termination, and the Pod reports `OOMKilled` with exit
code 137 ([assign memory resources][k8s-memory]). Part B reproduces it with a
256 MiB load under a 128Mi limit, on a Pod that restarts so its cgroup stays
readable. The manifests and the other steps are in Part B. This is the
evidence from step 9, read with the commands above. The recorded run printed
the previous log first, with its exit status and size, and then the rest:

```bash
kubectl -n "$NS" logs load-small --previous
kubectl -n "$NS" get pod load-small
kubectl -n "$NS" get pod load-small -o json | jq -c '.status.containerStatuses[0] | {restartCount, lastState: (.lastState.terminated | {reason, exitCode})}'
podmem load-small
```

<!-- gate: output -->
```text
kubectl logs --previous: exit status 0, 0 bytes
# ...
NAME         READY   STATUS    RESTARTS     AGE
load-small   1/1     Running   1 (1s ago)   3s
{"restartCount":1,"lastState":{"reason":"OOMKilled","exitCode":137}}
memory.max: 134217728
memory.peak: 134217728
oom_kill 4
```

The `--previous` log was empty in this recording: `kubectl` exited 0 and
printed 0 bytes. That fits a process that was killed before it printed, but
the log does not prove it, and the log is not a reliable check. In an earlier
recording of the same step ([run 49852232522][run-b6]) the kubelet no longer
had the dead container, and the body of the log was `unable to retrieve
container logs for containerd://` followed by the container ID, while
`kubectl` still exited 0. Read an empty log as a hint, and an `unable to
retrieve` line as no log at all. The `lastState` block is the evidence: reason
`OOMKilled`, exit code 137. The peak equals the limit, 134217728 bytes (128
MiB), so the process hit the wall. The `oom_kill` count reads 4 against a
`restartCount` of 1. This chapter does not trace why the two differ, and the
transcript records only the values. Read a non-zero count as the signal.

The GPU can sit idle during this failure, because the limit is on host RAM.
The events say nothing useful about the cause. Step 10 lists six events for
the Pod: Scheduled, Pulling, Pulled, Created, Started and a second Pulled. An
earlier recording also had a seventh, a Warning `BackOff` that says the
container is restarting. No event names an OOM. The cause is in the status, so
check the status first.

The fix is a higher memory limit, sized from what the load measures. Step 11
runs the same load under 512Mi. The Pod ends `Completed` with exit 0,
`oom_kill` is 0, and `memory.peak` is 274,092,032 bytes, about half the 512
MiB limit. That measured peak is the number to size from. Set `limits.memory`
above the peak you measure for your real load, and leave room for spikes you
did not measure. The lab gives no margin, so choose one for your workload and
measure again after the change. A loader that does not hold the whole
checkpoint in host memory is the other fix, and it needs less limit to begin
with.

A multi-GPU Pod adds a cause this lab does not show. The vLLM page on
conserving memory says that with tensor parallelism "each process will read
the whole model and split it into chunks" ([vLLM: conserving
memory][vllm-conserve]). The Pod's memory limit covers every rank process
plus any memory-backed `emptyDir`, such as the `/dev/shm` volume above. So
the single-process peak this lab measured understates it. Measure
`memory.peak` with your real tensor-parallel degree, and size from that. The
page speaks of disk reading time. That each rank also stages the model in host
RAM is the reading to measure, not a figure this chapter recorded.

In the Pod spec the change is the `resources` block of the baseline in
[01.03][c0103]. The request and the limit move together, as in Part B:

```yaml
resources:
  requests:
    cpu: 50m
    memory: 512Mi
  limits:
    memory: 512Mi
```

Evicted Pods and node-level memory exhaustion are different failures. Those
belong to [19.01][c1901]. The cgroup detail is in [19.02][c1902].

### CUDA out of memory: the process, mid-run

This failure is in the process, not in the container's RAM. The process was
running. It asked the GPU for a block of VRAM, the card had less free than the
request, and PyTorch raised an exception. The lab does not run this case. The
message is quoted from PyTorch v2.15.0, `c10/cuda/CUDACachingAllocator.cpp` at
line 2065 ([source][pytorch-alloc]). It begins, with the figures left as
placeholders:

```text
CUDA out of memory. Tried to allocate X. GPU N has a total capacity of T of which F is free.
```

Further on, the message reports that `A` is allocated by PyTorch and `R` is
reserved by PyTorch but unallocated. If R is large, the message suggests
`PYTORCH_CUDA_ALLOC_CONF=expandable_segments:True` to avoid fragmentation. Read
R and F before you set it. A small R means the hint will not help, and you
need less work in the process or a card with more VRAM.

The Pod side differs from the host RAM case. Expect reason `Error` and a
non-zero exit code, which was not shown here. If `lastState` shows 137 with
reason `OOMKilled`, the problem is host RAM and the first row applies. If it
shows `Error` with another code, and the log holds the CUDA message, this is
the case. With several rank processes, the log, not the exit code alone, names
the memory. The DCGM framebuffer
metric shows how full the card was.

### The KV cache that cannot be allocated: the engine, at start

The engine sizes its KV cache before it serves anything. It takes the memory
budget and the context length you set, and checks that the cache can hold one
request at full length. If it cannot, it stops. In vLLM v0.35.0 the check is
in `vllm/v1/core/kv_cache_planning.py` at lines 99 to 137. Line 109 holds `No
available memory for the cache blocks.` The caller that subtracts the null
block from the budget before the check is at lines 1410 to 1420. The CUDA
variant of the startup check is in `vllm/v1/worker/gpu_worker.py` at line
1216, which reports the free memory on the device at startup. Both are cited
from the v0.35.0 source and not run here ([kv_cache_planning.py][vllm-kvplan],
[gpu_worker.py][vllm-worker]).

Part C runs the CPU version. The lab sets a 128 MiB cache with
`--kv-cache-memory-bytes` and asks for `--max-model-len 8192`. The manifest
and the whole run are in Part C, step 5. The step shows the engine refusing to
start:

```bash
kubectl -n "$NS" get pod vllm-refused
kubectl -n "$NS" get pod vllm-refused -o json | jq -c '.status.containerStatuses[0].state.terminated | {reason, exitCode}'
```

<!-- gate: output -->
```
NAME           READY   STATUS   RESTARTS   AGE
vllm-refused   0/1     Error    0          2m26s
{"reason":"Error","exitCode":1}
```

<!-- gate: output -->
```
ValueError: To serve at least one request with the model's max seq len (8192), (0.35 GiB KV cache
is needed, which is larger than the available KV cache memory (0.12 GiB). Based on the available
memory, the estimated maximum model length is 2688. Try increasing `gpu_memory_utilization` when
initializing the engine (this flag also controls CPU memory reservation on the CPU backend, despite
its name). Decreasing `max_model_len` also reduces what is needed. See
https://docs.vllm.ai/en/latest/configuration/conserving_memory/ for more details.
RuntimeError: Engine core initialization failed. See root cause above. Failed core proc(s): {}
```

The reason is `Error` with exit 1, and the Pod was not OOMKilled. The engine
never served a request, and the log names the KV cache as the cause. The
estimate of 2688 is the context length the budget can hold. The 8192 you asked
for needs 0.35 GiB, and 0.12 GiB is available.

The hint says "Try increasing `gpu_memory_utilization`". On this CPU run the
cache is set by `--kv-cache-memory-bytes`, which ignores that setting
([cache.py][vllm-cache-bytes]). So the hint is generic. The function that
builds it, `_more_kv_cache_memory_hint` in [kv_cache_planning.py][vllm-hint],
returns that sentence when the extensible KV cache is off, as it is on this CPU
run, and a different one when it is on: the cache already takes all the device
memory left after the model, so decrease `max_model_len` or `max_num_seqs`.
Read the numbers above the hint first. They say the context is too long for the
cache.

The check that separates this from a RAM kill is the same as before: reason
`Error` with exit 1, a `ValueError` about the KV cache in the log. Exit 137
would point to host RAM instead.

### The fix for each, and a fix that backfires

Row one is fixed by a higher `limits.memory`, sized from the measured peak, as
the OOMKilled section showed. Nothing else changes.

Row two has two fixes. The allocator hint helps only when reserved but
unallocated memory is the large part. The other fix is to make the process
hold less at once, or to move it to a card with more VRAM. The message does
not say which, so read R and F before you choose.

Row three has a ladder. Go down it in order, cheapest first, and stop when the
engine starts:

1. Lower `--max-model-len`. The message says "Decreasing `max_model_len` also
   reduces what is needed". The conserving-memory page also lists lowering
   `max_num_seqs` ([vLLM: conserving memory][vllm-conserve]). This costs
   context length and nothing else. The Part C run fixes it this way.
2. Raise the budget. Set `--gpu-memory-utilization` higher, or leave it unset
   when the card has room. In v0.35.0 an unset value means 1.0 with the
   extensible KV cache on CUDA and ROCm, and 0.92 otherwise
   ([cache.py][vllm-cache]). `--kv-cache-memory-bytes` sets the cache size
   directly and ignores `gpu_memory_utilization`.
3. Quantise the model. The conserving-memory page says quantized models "take
   less memory at the cost of lower precision". This is a model choice, so
   check quality before you ship it.
4. Add tensor parallelism, within the rules. The engine setting is
   `tensor_parallel_size`. The attention heads must divide by it. The KV heads
   must divide by it too, or the degree must be a multiple of the KV heads, in
   which case the heads are replicated ([model.py][vllm-model],
   [linear.py][vllm-linear]). Qwen2.5-7B-Instruct has 28 attention heads and 4
   KV heads, so 1, 2 and 4 pass both rules. 8 fails the head rule, since 28 is
   not divisible by 8. Tensor parallelism adds synchronisation, and the
   optimisation page lists that cost ([optimization][vllm-opt]).
5. Use a larger MIG slice. On an H100 80GB, MIG offers 1g.10gb (7 slices),
   1g.20gb (4), 2g.20gb (3), 3g.40gb (2), 4g.40gb (1) and 7g.80gb (1) ([MIG
   profiles][mig]). The GPU Operator's mixed strategy exposes a slice as a
   resource named for its profile, such as `nvidia.com/mig-3g.40gb` ([GPU
   Operator MIG][mig-op]). For the card side, see [12.02][c1202].
6. Move to a bigger card last. It costs the most, and the steps above often
   make it unnecessary.

The fix that backfires is lowering `--gpu-memory-utilization` to make room. It
looks like a way to stop an out-of-memory error, since it leaves headroom on
the card. The v0.35.0 source says the opposite: "A lower value takes memory
away from the KV cache." A smaller cache makes the KV refusal in row three
worse, and the engine refuses to start with less room than before. Lowering
the setting is not a blanket fix. Leave it unset when the card has room, and
raise it only when the KV cache needs the room.

Part C is a CPU stand-in. What it shows is the sizing check, the log line and
the exit status. The CUDA allocator and the GPU budget behave differently, so
measure on the card you will run on before you trust any figure from this
section.

## Hands-on: serving arithmetic and a memory kill

**Run it with its script.** The blocks below show what
[labs/12-17.sh](../examples/security-lab/labs/12-17.sh) runs for Parts A and
B, and [labs/12-17-vllm.sh](../examples/security-lab/labs/12-17-vllm.sh) for
Part C, so do not paste them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/12-17.sh`, and for Part C
`bash full-guide/examples/security-lab/labs/12-17-vllm.sh`.

The lab runs the sums before any Pod runs, then puts a load under a memory
limit and starts a real engine. Part A is a set of calculators with tests.
Part B is a Pod whose memory limit is below its working set. Part C is a vLLM
server that cannot allocate its KV cache. The calculators say whether a model
should fit. Only the engine's own start shows that it does, so the two are
kept apart on purpose.

### Lab header

- **Tier.** Tier A. Run it only against clusters you own. Part A needs no
  cluster and no GPU. Parts B and C need a kind cluster.
- **Versions.** kind v0.33.0, node Kubernetes v1.37.0, kubectl v1.37.2, Helm
  v3.22.1.
- **Engine image.** vLLM v0.35.0 CPU image `vllm/vllm-openai-cpu`, tag
  `v0.35.0-x86_64`, pinned by digest
  `sha256:5af55dea0e78377c16e1c54d328e6a39134d62ea6c88374fd6bebe2918977a35`.
- **Base image.** `python:3.12-slim`, pinned by digest
  `sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016`.
  Both digests were checked against the registry on 2026-12-16.
- **Model.** SmolLM2-135M-Instruct at commit
  `12fd25f77366fa6b3b4b768ec3050bf629380bac`. Every file is checked against
  its SHA-256 before it is used, and the script stops if one does not match.
  The list is the one in [`labs/12-13-vllm.sh`][lab-1213], which
  [12.13][c1213] verified.
- **Calculators.** Python 3.9 or later, standard library only. The recording
  ran Python 3.14.4.
- **Scripts and evidence.** [`labs/12-17.sh`][lab-1217] has 13 steps and holds
  Parts A and B. [`labs/12-17-vllm.sh`][lab-1217v] has 9 steps, named `part C,
  step N`, and holds Part C. [`evidence/12-17.txt`][evidence] is the
  transcript this chapter quotes, with Part C under a comment header. The
  calculator code is in [`examples/serving-calc/`][calc].
- **Where it was recorded.** Both scripts are "Runner recording"s, made on
  GitHub Actions runners with 4 vCPU, Ubuntu 26.04.1 LTS and Docker 29.4.2.
  `12-17-vllm.sh` ran with about 16 GiB of memory and kernel 7.0.0-1020-azure.
  `12-17.sh` ran with about 15 GiB and kernel 7.0.0-1018-aws, as its header
  says, and is [run 49853207003][run-b7]. The lab host stayed full for 2
  minutes, so the harness sent that run to a runner. `12-17-vllm.sh` is [run
  49838421833][run-c4]. It is heavy: the server requests 3Gi of memory and the
  lab needs about 6 GiB of free disk, so Part C does not fit the lab host that
  12.13 describes (4 vCPU, about 7 GiB of memory). Every block below was
  recorded on a runner.
- **Memory, measured.** In Parts A and B the kind node container used 552.8
  MiB. The load Pod peaked at 274,092,032 bytes, about 261 MiB. In Part C the
  node container used 4.427 GiB with the last server up, and 4.524, 5.583 and
  5.643 GiB in the three earlier recordings. Each figure is a single `docker
  stats` sample, not a peak. The footprint section has the pressure counters.
- **Cleanup.** The scripts delete the namespaces `p12-17-oom` and
  `p12-17-vllm` at the end. Nothing reaches a cloud. They require a kubectl
  context whose name starts with `kind-`, and they refuse a remote Docker
  engine.
- **First attempts.** Part A passed all of its tests (24, then 25 after the
  review) on the first run. Part B took seven recordings and Part C took four.
  What did not work the first time has the details.

### Part A: the calculators and their tests

Part A is arithmetic only. The calculators take a model's published
hyperparameters and print what each parallel split leaves on each GPU. Most of
the 25 tests reproduce a published figure, listed below. The rest check
invariants: the budget never goes below zero, the overhead comes off the
budget, an invalid degree is flagged, and pipeline stages leave the decode
ceiling unchanged.

Every figure is a formula over published hyperparameters. The Llama 3
paper's [Table 3][llama3] gives the 70B, 8B and 405B shapes, and the
[Qwen2.5-7B-Instruct `config.json`][qwen-config] gives that model's shape.
"Llama 3.1 70B" is the nominal 70e9 parameters, as the Hugging Face blog
rounds it. The tests prove that the calculator's arithmetic matches the
published arithmetic. No test proves that a model fits on a card. Only the
engine's own start proves that, and that is Part C.

#### The calculators

[`serving_calc.py`][calc] has three commands: `report` for one model on one
setup, `tp` for the degrees a model accepts, and `wire` for the bytes the two
splits put on a link. The commands in this chapter use `$calc` for the
calculator command, as set in Memory per GPU, and `$CALCDIR` for the folder
that holds the tests. The rule for valid degrees is
`tensor_parallel_is_valid`, shown in full under "KV heads and the
tensor-parallel rule". Four more functions carry the memory and decode
arithmetic:

```python
def weights_per_gpu_bytes(params, bytes_per_param, tp=1, pp=1):
    return params * bytes_per_param / (tp * pp)

def kv_bytes_per_token_per_gpu(layers, kv_heads, hd, kv_bytes=2, tp=1, pp=1):
    return kv_bytes_per_token(math.ceil(layers / pp),
                              kv_heads_per_gpu(kv_heads, tp), hd, kv_bytes)

def kv_budget_per_gpu_bytes(gpu_gib, utilization, weights_bytes,
                            overhead_gib=0.0):
    return max(0.0, gpu_gib * GIB * utilization - weights_bytes
               - overhead_gib * GIB)

def decode_step_seconds(param_bytes, kv_bytes_per_seq, batch,
                        bandwidth_bytes_per_s, gpus=1):
    return (batch * kv_bytes_per_seq + param_bytes) / (
        gpus * bandwidth_bytes_per_s)
```

These are the bodies without their docstrings. The first divides the
parameter bytes over both degrees. The second counts the layers of the
largest pipeline stage and the KV heads one rank keeps. The third is the
budget identity from the mental model, floored at zero. The fourth is the JAX
Scaling Book's lower bound, where `gpus` is the tensor-parallel degree:
pipeline stages add no bandwidth for one sequence. `overhead_gib` defaults to
0, so every answer is a floor.

#### The published figures the tests reproduce

Each row is a published figure that a test reproduces. The link is the source
to open.

- **Hugging Face Llama 3.1 blog.** Weights: 70B at 140 GB in FP16 and 405B at
  810 GB in FP16. KV cache in FP16: 8B at 15.62 GB and 70B at 39.06 GB for
  128k tokens, and 70B at 4.88 GB for 16k tokens. The page says "GB" and the
  formula shows the figures are GiB, with 128k meaning 128,000 tokens. The
  page also excludes memory that PyTorch reserves for kernels and CUDA graphs.
  [Source][hf-llama31].
- **NVIDIA technical blog on inference optimization.** Llama 2 7B, 16-bit,
  batch 1, 4,096 tokens: the blog says "~2 GB", which is exactly 2 GiB
  (2,147,483,648 bytes). [Source][nvidia-inference].
- **JAX Scaling Book, "All About Transformer Inference".** LLaMA 2-13B with 40
  layers, 40 heads and head dimension 128, at 8,192 tokens in bf16: 6.7 GB.
  The page's pop quiz, a 30B dense int8 model on 16 TPU v5e chips with batch 4
  at 8,192 tokens, gives about 2.5 ms per decode step. Worked out, (4 x
  819.2e6 + 30e9) / (16 x 8.2e11) is about 2.54 ms. [Source][jax].
- **Megatron-LM paper.** A transformer layer needs two all-reduces in the
  forward path, one after self-attention and one after the MLP.
  [Source][megatron].
- **vLLM v0.35.0 source.** The tensor-parallel rule: [model.py][vllm-model]
  and [linear.py][vllm-linear].
- **12.13.** The one-card arithmetic for Qwen2.5-7B-Instruct on a 24 GiB GPU
  at 0.90, which gives 7.41 GiB and 138,839 tokens ([12.13][c1213]).

Step 1 of the lab runs the 25 tests. Runner recording:

```bash
python3 --version
python3 -I -m unittest discover -s "$CALCDIR" 2>&1 | tail -4
```

<!-- gate: output -->
```text
Python 3.14.4
----------------------------------------------------------------------
Ran 25 tests in 0.002s

OK

check: the calculator tests pass: ok
```

All 25 tests pass on the recorded run. The `check:` line is the lab's own
assertion over the same command. If your run prints `Ran 0 tests` and `OK`,
`$CALCDIR` is unset or wrong, and nothing was tested.

Steps 2 to 7 run the calculators. Each output is quoted where its
explanation sits, so it is not repeated here:

| Step | Runs | Quoted under |
|---|---|---|
| 2 | `tp`, two models | KV heads and the tensor-parallel rule |
| 3 | `report`, 70B, tp 1 to 8 | Weights over the degree |
| 4 | `report`, 12.13's card | KV cache per GPU, and what is left |
| 5 | `report`, 405B | KV cache per GPU, and what is left |
| 6 | `report`, decode ceiling | The decode ceiling |
| 7 | `wire`, 70B, batch 32 | Parallelism for serving |

Step 4 carries a check in the lab that 12.13's 138,839 tokens is reproduced,
and it passed: `check: 12.13's figure of 138,839 tokens is reproduced: ok`.

### Part B: a Pod whose memory limit is below its working set

This part sets a memory limit under what a process needs, lets the kernel kill
the process, and reads what the kernel recorded. It runs on a kind cluster, in
steps 8 to 13 of `labs/12-17.sh`. It needs no GPU. A loader that stages a
checkpoint in host memory before it moves the weights to the card hits a
memory limit the same way, so a plain load stands in for it. Every block in
this part is a Runner recording.

[19.01][c1901] owns the OOMKilled mechanism, and this part reuses it only to
measure `memory.peak` for sizing a limit, and to set that kill against the
engine's KV-cache error in Part C.

**Step 8. The namespace and its policy.** The script refuses to continue
unless the kubectl context starts with `kind-`, and refuses if the namespace
already exists. The namespace is `restricted` for enforce, audit and warn,
with no exception, and has a default-deny NetworkPolicy and a ServiceAccount
that mounts no token. The fields are explained in [01.01][c0101b],
[05.02][c0502] and [02.06][c0206].

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p12-17-oom
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-17-oom}
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: loader, namespace: p12-17-oom}
automountServiceAccountToken: false
```

```bash
kubectl apply -f namespace.yaml
kubectl get ns "$NS" -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```text
kubectl context: kind-bookstore
# ...
namespace/p12-17-oom created
networkpolicy.networking.k8s.io/default-deny created
serviceaccount/loader created
NAME         STATUS   AGE   ENFORCE
p12-17-oom   Active   0s    restricted
```

The two Pods are `load-small` and `load-large`. Both run the same image, and
both read a 256 MiB buffer into memory, print its size and hold it for 20
seconds, the way a naive loader stages weights in host memory. The hold keeps
the Pod's cgroup readable while the Pod runs. Both carry the baseline from
[01.01][c0101b], with the memory request equal to the limit, as [01.03][c0103]
sets out. The image is pinned by digest, with the tag in a comment.
`readOnlyRootFilesystem` and the `/tmp` volume are explained in 01.01 and not
repeated here. `load-small` has a 128Mi limit and `restartPolicy: Always`. The
script writes this manifest from a function, so the manifest below is what
that function prints.

```yaml
apiVersion: v1
kind: Pod
metadata: {name: load-small, namespace: p12-17-oom, labels: {app: loader}}
spec:
  restartPolicy: Always
  serviceAccountName: loader
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: loader
      image: python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 # 3.12-slim
      command: ["python3", "-c", "import time; b = b'x' * (256 * 1024 * 1024); print('loaded', len(b) // 1048576, 'MiB', flush=True); time.sleep(20)"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 50m, memory: 128Mi}
        limits: {memory: 128Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
```

**Step 9. Deliberate failure: a 256 MiB load under a 128Mi memory limit.**
This is the failure the part is about. The Pod is expected to be OOMKilled.
The `podmem` function in the script finds the Pod's cgroup by its UID on the
node and prints `memory.max`, `memory.peak` and the `oom_kill` count from
`memory.events`. This is the function, so you can read the same numbers on
your own kind cluster. `$NODE` is the name of the kind node's container, and
the `find` matches the systemd and the cgroupfs naming of a Pod's folder:

```bash
podmem() {
  local u; u=$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.metadata.uid}')
  docker exec "$NODE" sh -c "d=\$(find /sys/fs/cgroup -type d \\( -name '*pod${u//-/_}.slice' -o -name 'pod$u' \\) | head -1); echo memory.max: \$(cat \$d/memory.max); echo memory.peak: \$(cat \$d/memory.peak); grep -E '^oom_kill ' \$d/memory.events"
}
```

Read the cgroup while the Pod is fresh, because the kubelet removes the folder
of a finished Pod soon after. The step itself runs these commands:

```bash
grep -A3 'resources:' load-small.yaml
kubectl apply -f load-small.yaml
kubectl -n "$NS" logs load-small --previous >previous.log 2>&1; rc=$?
echo "kubectl logs --previous: exit status $rc, $(wc -c <previous.log | tr -d ' ') bytes"
cat previous.log; echo
kubectl -n "$NS" get pod load-small
kubectl -n "$NS" get pod load-small -o json | jq -c '.status.containerStatuses[0] | {restartCount, lastState: (.lastState.terminated | {reason, exitCode})}'
podmem load-small
```

The script reads the previous log first, as soon as the first kill shows in
the status, because that is the check most likely to disappear.

<!-- gate: output -->
```text
      resources:
        requests: {cpu: 50m, memory: 128Mi}
        limits: {memory: 128Mi}
      volumeMounts:
pod/load-small created
# ...
kubectl logs --previous: exit status 0, 0 bytes
# ...
NAME         READY   STATUS    RESTARTS     AGE
load-small   1/1     Running   1 (1s ago)   3s
{"restartCount":1,"lastState":{"reason":"OOMKilled","exitCode":137}}
memory.max: 134217728
memory.peak: 134217728
oom_kill 4

check: the container was OOMKilled with exit code 137: ok
```

The status is the first place the cause shows. `restartCount` is 1, and
`lastState` names `OOMKilled` with exit code 137. The `--previous` log is
empty: exit status 0 and 0 bytes. The kernel may have stopped the process
before it printed, but that is a reading of the empty log, not something the
log shows. `memory.max` and `memory.peak` are both
134217728 bytes, which is the 128 MiB limit. `oom_kill` is 4 in the same
reading. This chapter did not trace why that count is higher than the restart
count. Read a non-zero `oom_kill` as the signal, and do not read its value as
a count of restarts.

**Step 10. The events show a back-off, not the cause.** The status named the
cause in step 9. The events show what the kubelet did next.

```bash
kubectl -n "$NS" get events --field-selector involvedObject.name=load-small -o custom-columns=TYPE:.type,REASON:.reason,MESSAGE:.message --no-headers | cut -c1-110
```

<!-- gate: output -->
```text
Normal   Scheduled   Successfully assigned p12-17-oom/load-small to bookstore-control-plane
Normal   Pulling     Pulling image "python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c
Normal   Pulled      Successfully pulled image "python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206
Normal   Created     Container created
Normal   Started     Container started
Normal   Pulled      Container image "python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee78
```

No event names an OOM. The reason is in the container status, so read that
first. An earlier recording of the same step ended with a seventh event, a
Warning `BackOff` that says the container is restarting. This recording shows
six, so the list can differ in length between runs.

**Step 11. The same load with a 512Mi limit completes.** `load-large` is the
same manifest with three values changed: its name, `memory: 512Mi` in the
request and the limit, and `restartPolicy: Never`. The script waits until the
log shows `loaded`, reads the cgroup while the Pod is still holding the
buffer, and then waits for the Pod to finish.

```yaml
apiVersion: v1
kind: Pod
metadata: {name: load-large, namespace: p12-17-oom, labels: {app: loader}}
spec:
  restartPolicy: Never
  serviceAccountName: loader
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: loader
      image: python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 # 3.12-slim
      command: ["python3", "-c", "import time; b = b'x' * (256 * 1024 * 1024); print('loaded', len(b) // 1048576, 'MiB', flush=True); time.sleep(20)"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 50m, memory: 512Mi}
        limits: {memory: 512Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
```

```bash
kubectl apply -f load-large.yaml
kubectl -n "$NS" get pod load-large
podmem load-large
kubectl -n "$NS" get pod load-large
kubectl -n "$NS" get pod load-large -o json | jq -c '.status.containerStatuses[0].state.terminated | {reason, exitCode}'
kubectl -n "$NS" logs load-large
```

<!-- gate: output -->
```text
pod/load-large created
# ...
NAME         READY   STATUS    RESTARTS   AGE
load-large   1/1     Running   0          1s
memory.max: 536870912
memory.peak: 274092032
oom_kill 0
# ...
NAME         READY   STATUS      RESTARTS   AGE
load-large   0/1     Completed   0          23s
{"reason":"Completed","exitCode":0}
loaded 256 MiB

check: the larger limit completes: ok
```

While it ran, the cgroup's `memory.peak` was 274,092,032 bytes, which is under
the 536,870,912-byte limit, and `oom_kill` was 0. The Pod then ended
`Completed` with exit code 0, 23 seconds after it was created: the 20-second
hold is most of that.

**Why `load-small` restarts.** Recordings 2 and 3 gave it
`restartPolicy: Never`. They found the cgroup of the Completed Pod but none
for the OOMKilled one, so there was nothing to read. A Pod that restarts keeps
its cgroup, so its counters can be read after the kill. That is what happened
in these runs. The lab states no rule about when the kubelet removes a cgroup.

**Step 12. The footprint of the cluster for this part.**

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "$NODE"
cat /proc/pressure/memory 2>&1
```

<!-- gate: output -->
```text
NAME                      CPU %     MEM USAGE / LIMIT
bookstore-control-plane   22.38%    552.8MiB / 15.33GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=1552
full avg10=0.00 avg60=0.00 avg300=0.00 total=1171
```

**Step 13. Tear down.**

```bash
kubectl delete ns "$NS" --wait=true --timeout=180s
kubectl get ns "$NS" 2>&1 | head -2
```

<!-- gate: output -->
```text
namespace "p12-17-oom" deleted
Error from server (NotFound): namespaces "p12-17-oom" not found

checks failed: 0
```

### Part C: an engine that cannot allocate its KV cache (runner)

Runner, not reproducible on a small host. This part starts a real vLLM server
on the CPU backend, in `labs/12-17-vllm.sh`. The server requests 2 CPU and 3Gi
of memory with a 6Gi limit, and the lab needs about 6 GiB of free disk. The
comment header of the Part C recording in the evidence file names the run URL.
The namespace is `restricted` with a default-deny NetworkPolicy and no allow
rule, because nothing in the lab needs the network once the model is copied in
with `kubectl`: the server is called from inside its own Pod. The model
download and the loader Pod follow the pattern of [12.13 Part 6][c1213p6],
which explains them. The Part C steps are numbered from 1 again and are named
`part C, step N`, so they do not repeat the numbers of Parts A and B.

On the CPU backend, `--kv-cache-memory-bytes` is the stand-in for what a GPU
leaves for the cache after the weights. Each run starts the same server with a
KV cache of a fixed size and a maximum context length, and only those two
values change between runs.

**Part C, step 1. The namespace and its policy.** Runner, not reproducible on
a small host.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p12-17-vllm
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-17-vllm}
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: loader, namespace: p12-17-vllm}
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: vllm, namespace: p12-17-vllm}
automountServiceAccountToken: false
```

```bash
kubectl apply -f namespace.yaml
kubectl get ns "$NS" -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```text
kubectl context: kind-bookstore
# ...
namespace/p12-17-vllm created
networkpolicy.networking.k8s.io/default-deny created
serviceaccount/loader created
serviceaccount/vllm created
NAME          STATUS   AGE   ENFORCE
p12-17-vllm   Active   0s    restricted
```

**Part C, step 2. The model, checked against its SHA-256 list.** Runner, not
reproducible on a small host.

```bash
for f in $(awk '{print $2}' model.sha256); do curl -fsSL --retry 3 -o model/$f "https://huggingface.co/$REPO/resolve/$REV/$f" || echo "download failed: $f"; done; (cd model && sha256sum -c ../model.sha256)
du -sh model | cut -f1
```

<!-- gate: output -->
```text
config.json: OK
generation_config.json: OK
merges.txt: OK
model.safetensors: OK
special_tokens_map.json: OK
tokenizer.json: OK
tokenizer_config.json: OK
vocab.json: OK
260M

check: every model file matches its pinned SHA-256: ok
```

The model is SmolLM2-135M-Instruct at commit
`12fd25f77366fa6b3b4b768ec3050bf629380bac`. The step checks every file
against the SHA-256 list before anything is copied.

**Part C, step 3. A volume for the model, a loader Pod, and the model copied
in.** Runner, not reproducible on a small host. The loader Pod mounts the
volume read-write, takes the model with `tar` over `kubectl exec`, and is
deleted. The volume stays for the servers.

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: models, namespace: p12-17-vllm}
spec:
  accessModes: ["ReadWriteOnce"]
  resources: {requests: {storage: 2Gi}}
---
apiVersion: v1
kind: Pod
metadata: {name: loader, namespace: p12-17-vllm, labels: {app: loader}}
spec:
  serviceAccountName: loader
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: loader
      image: python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 # 3.12-slim
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 100m, memory: 128Mi}
        limits: {memory: 512Mi}
      volumeMounts:
        - {name: models, mountPath: /models}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: models, persistentVolumeClaim: {claimName: models}}
    - {name: tmp, emptyDir: {}}
```

```bash
kubectl apply -f loader.yaml | grep -E 'pod|persistentvolumeclaim'
kubectl -n "$NS" wait --for=condition=Ready pod/loader --timeout=300s
kubectl -n "$NS" exec loader -- mkdir -p /models/smollm2 && tar -C model -cf - . | kubectl -n "$NS" exec -i loader -- tar -xf - -C /models/smollm2 --no-same-owner
kubectl -n "$NS" exec loader -- du -sh /models/smollm2
kubectl -n "$NS" delete pod loader --wait=true >/dev/null && echo "loader removed; the volume stays"
```

<!-- gate: output -->
```text
persistentvolumeclaim/models created
pod/loader created
pod/loader condition met
260M    /models/smollm2
loader removed; the volume stays
```

**Part C, step 4. The arithmetic for this model.** Runner, not reproducible on
a small host.

```bash
awk 'BEGIN{b=2*30*3*64*4; need=8192*b; have=134217728; printf "KV bytes per token = 2 x 30 x 3 x 64 x 4 = %d\n", b; printf "8192 tokens need %d bytes = %.3f GiB\n", need, need/1073741824; printf "a cache of %d bytes holds %d tokens = %.3f GiB\n", have, have/b, have/1073741824}'
```

<!-- gate: output -->
```text
KV bytes per token = 2 x 30 x 3 x 64 x 4 = 46080
8192 tokens need 377487360 bytes = 0.352 GiB
a cache of 134217728 bytes holds 2912 tokens = 0.125 GiB
```

The model has 30 layers, 3 KV heads and a head dimension of 64, and the server
runs it in float32 (`--dtype float32`), which is 4 bytes per value. One token
costs 46,080 bytes of KV cache. A context of 8,192 tokens needs 377,487,360
bytes, which is 0.352 GiB. A 128 MiB cache holds 2,912 tokens by this count.
The engine's estimate in step 5 is lower, and the explanation after step 5
says why.

Now the server itself. This is the Pod of the refused run, in full. It
carries the baseline, `restartPolicy: Never` so a start that fails ends the
Pod and leaves its log readable, and `enableServiceLinks: false` for the
reason [12.13][c1213p6] gives (a Service named `vllm` would inject a
`VLLM_PORT` that vLLM refuses). The environment turns off usage statistics,
keeps the engine offline, and points `HOME` and the caches at `/tmp`, because
the root filesystem is read-only. `/dev/shm` is a memory `emptyDir` of 1Gi,
the form the Threats and controls table named, and it is charged to the
Pod's memory. The server requests 3Gi and is limited to 6Gi, so that charge
fits. The script builds this manifest from one function. The two later Pods,
`vllm-short` and `vllm-large`, are the same manifest with the name and one
argument changed each. `vllm-short` has `--max-model-len 2048` and keeps
`--kv-cache-memory-bytes 134217728`. `vllm-large` keeps `--max-model-len 8192`
and has `--kv-cache-memory-bytes 536870912`. Steps 6 and 7 repeat these values.

```yaml
apiVersion: v1
kind: Pod
metadata: {name: vllm-refused, namespace: p12-17-vllm, labels: {app: vllm}}
spec:
  restartPolicy: Never
  serviceAccountName: vllm
  automountServiceAccountToken: false
  enableServiceLinks: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: vllm
      image: vllm/vllm-openai-cpu@sha256:5af55dea0e78377c16e1c54d328e6a39134d62ea6c88374fd6bebe2918977a35 # v0.35.0-x86_64
      args: ["/models/smollm2", "--served-model-name", "smollm2", "--host", "0.0.0.0", "--port", "8000", "--dtype", "float32", "--max-model-len", "8192", "--max-num-seqs", "4", "--kv-cache-memory-bytes", "134217728"]
      env:
        - {name: HF_HUB_OFFLINE, value: "1"}
        - {name: VLLM_NO_USAGE_STATS, value: "1"}
        - {name: DO_NOT_TRACK, value: "1"}
        - {name: HOME, value: /tmp}
        - {name: XDG_CACHE_HOME, value: /tmp/.cache}
        - {name: XDG_CONFIG_HOME, value: /tmp/.config}
      ports: [{containerPort: 8000}]
      startupProbe: {httpGet: {path: /health, port: 8000}, periodSeconds: 10, failureThreshold: 90}
      resources:
        requests: {cpu: "2", memory: 3Gi}
        limits: {memory: 6Gi}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      volumeMounts:
        - {name: models, mountPath: /models, readOnly: true}
        - {name: tmp, mountPath: /tmp}
        - {name: shm, mountPath: /dev/shm}
  volumes:
    - {name: models, persistentVolumeClaim: {claimName: models, readOnly: true}}
    - {name: tmp, emptyDir: {sizeLimit: 2Gi}}
    - {name: shm, emptyDir: {medium: Memory, sizeLimit: 1Gi}}
```

**Part C, step 5. Deliberate failure: `--max-model-len 8192` with a 128 MiB KV
cache.** Runner, not reproducible on a small host. The step applies the Pod
above, waits for it to fail, then reads the status and the lines of the log
that carry the verdict. `verdict` is a function in the script: it greps the
log for the lines you give it and wraps them at 100 columns. Its whole
definition is one line:

```bash
verdict() { kubectl -n "$NS" logs "$1" 2>&1 | grep -E "$2" | fold -s -w 100 | sed 's/[[:space:]]*$//'; }
```

```bash
kubectl apply -f vllm-refused.yaml
kubectl -n "$NS" get pod vllm-refused
kubectl -n "$NS" get pod vllm-refused -o json | jq -c '.status.containerStatuses[0].state.terminated | {reason, exitCode}'
verdict vllm-refused "^ValueError|^RuntimeError"
```

<!-- gate: output -->
```text
pod/vllm-refused created
# ...
NAME           READY   STATUS   RESTARTS   AGE
vllm-refused   0/1     Error    0          2m26s
{"reason":"Error","exitCode":1}
# ...
ValueError: To serve at least one request with the model's max seq len (8192), (0.35 GiB KV cache
is needed, which is larger than the available KV cache memory (0.12 GiB). Based on the available
memory, the estimated maximum model length is 2688. Try increasing `gpu_memory_utilization` when
initializing the engine (this flag also controls CPU memory reservation on the CPU backend, despite
its name). Decreasing `max_model_len` also reduces what is needed. See
https://docs.vllm.ai/en/latest/configuration/conserving_memory/ for more details.
RuntimeError: Engine core initialization failed. See root cause above. Failed core proc(s): {}

check: the engine refused to start and the Pod was not OOMKilled: ok
check: the log names the KV cache as the cause: ok
```

This failure is not an OOM kill. The Pod ends in `Error` with exit code 1,
and the log names the KV cache. The `ValueError` says that 8,192 tokens need
0.35 GiB and that the available cache is 0.12 GiB. It also gives an estimated
maximum length of 2688.

The 2688 comes from the block size. With 128-token blocks, 22 blocks fit in
128 MiB, which is 2,816 tokens. That is the figure the next run prints. The
planner holds one block back, the null block that the block pool always keeps
([kv_cache_planning.py, lines 1410-1420][vllm-nullblock] reserves it, and the
comment in the source names it). So 21 blocks remain, and 21 x 128 = 2,688.
[12.13][c1213] reads the CPU block size as 128 from the source, and these
numbers agree with that. The chapter claims no more than the arithmetic.

The message still says to increase `gpu_memory_utilization`, though the
cache was set with `--kv-cache-memory-bytes`, which ignores that setting. The
hint is generic. In v0.35.0 the function that builds it has a branch for the
extensible KV cache that says something else, and the CPU run takes the other
sentence. The numbers above the hint are the part to read.

**Part C, step 6. Fix 1: keep the cache, and lower `--max-model-len` to
2048.** Runner, not reproducible on a small host. The Pod `vllm-short` is the
manifest above with `--max-model-len 2048`. The `ask.py` script posts one
completion request to the server from inside the Pod and prints the model
name and the completion tokens.

```bash
kubectl apply -f vllm-short.yaml
kubectl -n "$NS" wait --for=condition=Ready pod/vllm-short --timeout=1200s
verdict vllm-short "KV cache size"
kubectl -n "$NS" exec -i vllm-short -- python3 - < ask.py
```

<!-- gate: output -->
```text
pod/vllm-short created
pod/vllm-short condition met
(EngineCore pid=47) INFO 12-16 15:58:51 [kv_cache_utils.py:1218] CPU KV cache size: 2,816 tokens,
Maximum concurrency for 2,048 tokens per request: 1.38x
{"model": "smollm2", "completion_tokens": 8}

check: a 2048-token context starts in the 128 MiB cache: ok
```

The engine reports 2,816 tokens of cache. That is 22 blocks of 128 tokens,
the figure the refused run did not reach. A 2,048-token context fits, and
the concurrency line reads 1.38x for that length. The request completes with
8 completion tokens.

**Part C, step 7. Fix 2: keep `--max-model-len 8192`, and raise the cache to
512 MiB.** Runner, not reproducible on a small host. The Pod `vllm-large` is
the manifest above with `--max-model-len 8192` and
`--kv-cache-memory-bytes 536870912`.

```bash
kubectl apply -f vllm-large.yaml
kubectl -n "$NS" wait --for=condition=Ready pod/vllm-large --timeout=1200s
verdict vllm-large "KV cache size"
kubectl -n "$NS" exec -i vllm-large -- python3 - < ask.py
```

<!-- gate: output -->
```text
pod/vllm-large created
pod/vllm-large condition met
(EngineCore pid=47) INFO 12-16 16:00:57 [kv_cache_utils.py:1218] CPU KV cache size: 11,648 tokens,
Maximum concurrency for 8,192 tokens per request: 1.42x
{"model": "smollm2", "completion_tokens": 8}

check: a 8192-token context starts in the 512 MiB cache: ok
```

At 512 MiB the cache holds 11,648 tokens, which is 91 blocks of 128 (512 MiB
divided by 5,898,240 bytes per block, rounded down). The 8,192-token context
fits, with a concurrency of 1.42x.

**Part C, step 8. The footprint, with the last server still running.**
Runner, not reproducible on a small host.

```bash
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,CPU_REQ:.spec.containers[0].resources.requests.cpu,MEM_REQ:.spec.containers[0].resources.requests.memory,MEM_LIMIT:.spec.containers[0].resources.limits.memory
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "$NODE"
cat /proc/pressure/memory 2>&1
nproc
```

<!-- gate: output -->
```text
NAME         CPU_REQ   MEM_REQ   MEM_LIMIT
vllm-large   2         3Gi       6Gi
NAME                      CPU %     MEM USAGE / LIMIT
bookstore-control-plane   81.36%    4.427GiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=2073
full avg10=0.00 avg60=0.00 avg300=0.00 total=2054
4
```

This is one sample taken while the last server was running. It is not a peak.

**Part C, step 9. Tear down.** Runner, not reproducible on a small host.

```bash
kubectl delete ns "$NS" --wait=true --timeout=300s
kubectl get ns "$NS" 2>&1 | head -2
```

<!-- gate: output -->
```text
namespace "p12-17-vllm" deleted
Error from server (NotFound): namespaces "p12-17-vllm" not found

checks failed: 0
```

### The footprint

| Part | Node memory | Pressure |
|---|---|---|
| A | none, no cluster | none |
| B | 552.8MiB (step 12) | `some` 1552, `full` 1171 |
| C | 4.427GiB (step 8) | `some` 2073, `full` 2054 |

Part A is calculators only and ran no cluster. Parts B and C ran on kind nodes
whose limit was the runner's memory, 15.33GiB for B and 15.61GiB for C. The
pressure figures are the cumulative `total` counters of
`/proc/pressure/memory`, in microseconds. Each memory figure is one `docker
stats` sample, and Part C's was taken with the last server up.

The runner has 4 CPUs (`nproc` printed 4). Part C is the heavy part. The
server requests 2 CPU and 3Gi with a 6Gi limit. The memory figure is a single
sample, not a peak. The pressure lines are the cumulative `total` counters
from `/proc/pressure/memory` at the time of reading.

### Cleanup

Each part deletes its namespace with `--wait=true` and then checks that the
namespace is gone. The last line of each teardown step is the `NotFound`
error, which confirms the namespace no longer exists. In Part C the loader Pod
is removed in step 3, after the model is copied, and the `models` volume is
kept for the three server Pods that follow.

### What did not work the first time

Part B took six runs before the final one. Part C took four runs, and only
the log printing changed between them.

- **Part B, run 1** ([run 1][run-b1]). The script read the cgroup at
  `/sys/fs/cgroup/kubepods.slice`. That path is not on the node.
- **Part B, runs 2 and 3** ([run 2][run-b2], [run 3][run-b3]). The script
  found the cgroup of the Pod that Completed, and none for the Pod that was
  OOMKilled, which had `restartPolicy: Never`. The chapter does not explain
  why the second was missing, only that it was.
- **Part B, run 4** ([run 4][run-b4]). `load-small` used
  `restartPolicy: Always`. The restarting Pod kept its cgroup, so its counters
  could be read after the kill. This is the change the final run kept.
- **Part B, run 5** ([run 5][run-b5]). The same script, after a rename of the
  step titles. Its `--previous` log held the line `unable to retrieve
  container logs for containerd://` and the ID, glued to the script's next
  `echo`, which hid it behind `# ...` in the chapter.
- **Part B, run 6** ([run 6][run-b6]). The script printed the previous log
  first, with its exit status. The log body was again the `unable to retrieve`
  line, with exit status 0. In step 11 the cgroup of the finished `load-large`
  Pod was already gone, so `podmem` printed an empty `memory.max`.
- **Part B, final run** ([run 7][run-b7]). Both loaders hold their buffer for
  20 seconds, and the script reads `load-large`'s cgroup while it runs. The
  previous log was empty this time. This is the recording in the steps above.
- **Part C, four runs** ([run 1][run-c1], [run 2][run-c2], [run 3][run-c3],
  [run 4][run-c4]). The server refused as expected in all four. Only the log
  printing changed. The first run cut the engine's error at 420 characters, so
  the sentence that names the fix was missing, and it printed the error twice.
  The second run wrapped the lines but left a trailing space on each. The
  third stripped the spaces. The fourth renamed the steps to `part C, step N`,
  so they do not repeat the numbers of Parts A and B.

## Cited, not run

None of the following was run. No output from them appears above.

- **Real multi-GPU serving.** The runner had no GPU. Tensor-parallel and
  pipeline-parallel serving on real cards, and NCCL over NVLink or InfiniBand,
  are described from the sources in this section. The arithmetic is formulas
  and a published worked example, not a measured engine.
- **A real CUDA out-of-memory error.** The allocator message is quoted from
  [CUDACachingAllocator.cpp at v2.15.0, line 2065][pytorch-alloc]. Nothing
  here triggered it.
- **The CUDA refusal on startup.** The "Free memory on device" message is
  quoted from [gpu_worker.py at v0.35.0, line 1216][vllm-worker]. The runner
  took the CPU path.
- **The extensible KV cache on CUDA.** Its effect on
  `--gpu-memory-utilization` is read from [cache.py at v0.35.0, lines
  220-236][vllm-cache]. No CUDA engine ran to show it.
- **A MIG slice serving a model.** The `nvidia.com/mig-*` names are from the
  [GPU Operator MIG page][mig-op]. No MIG device was created here.
- **Preemption under real GPU load, and chunked-prefill timing.** The runner
  showed the CPU path only, and no lab in this guide shows a preemption.
  [12.13][c1213] explains recompute and names the
  `vllm:num_preemptions_total` counter.
- **Quantisation accuracy.** The trade-offs are from [arXiv
  2411.02355][x-arxiv-2411-02355], as cited in [12.13][c1213]. Nothing
  measured an accuracy number.
- **GPUDirect RDMA.** The Pod side (`IPC_LOCK`, a memory `emptyDir` at
  `/dev/shm`, `nvidia.com/gpu: 8`) and the Docker side (`--ipc=host`) are from
  the [vLLM parallelism page at v0.35.0][vllm-parallel]. The lab applied
  neither.
- **Collective cost models and bus bandwidth.** The ring and tree cost of an
  all-reduce, and the `busbw` figure that `nccl-tests` prints, are neither
  run nor taught here. The wire floor above is payload over link speed and
  nothing more. The upstream notes are the [nccl-tests performance
  page][x-nccl-perf].
- **Training parallelism and its arithmetic.** FSDP and ZeRO sharding,
  sequence and expert parallelism, bytes on the wire per training step, and
  training memory and MFU sizing were not run here and are not taught here;
  [12.22][c1222] teaches the
  arithmetic and checks it with calculators. The upstream sources are the
  [ZeRO paper][x-zero], the [PyTorch FSDP paper][x-fsdp], the
  [sequence-parallelism paper][x-seqpar] and the [GShard paper][x-gshard] for
  expert parallelism.
- **The RDMA device plugins and network operators.** The SR-IOV and RDMA
  device plugins, the NVIDIA Network Operator and the AWS Elastic Fabric
  Adapter were neither run nor taught here. No `rdma/hca` resource was
  advertised or requested. The upstream sources are the [SR-IOV device
  plugin][x-sriov], the [RDMA shared device plugin][x-rdma-plugin], the
  [Network Operator docs][x-netop] and the [EFA page for EKS][x-efa].
- **`hostNetwork` and locked memory.** Admission of a Pod that uses
  `hostNetwork` or raises the locked-memory limit for RDMA was not run here.
  The `IPC_LOCK` capability is cited above and nothing more. [12.22][c1222-rdma]
  runs that admission, against a resource it advertises by hand.
- **NCCL environment variables and the topology dump.** The variables that
  steer NCCL, and `nvidia-smi topo -m` to read how the cards connect, were
  not run. The upstream source is the [NCCL environment variables
  page][x-nccl-env]. [12.22][c1222-nccl] tabulates the variables from that page,
  and it does not run them either.
- **RoCE prerequisites.** What a RoCE fabric needs before RDMA works, such as
  the GID index NCCL uses, was neither run nor taught here. The
  `NCCL_IB_GID_INDEX` entry on the [NCCL environment variables
  page][x-nccl-env] is the upstream starting point.
- **The refusal of `hostIPC`.** The Baseline rule is cited from the [Pod
  Security Standards][pss]. No admission controller refused a Pod for it in
  this lab.
- **Vendor figures.** Every GPU figure here is from a vendor page dated
  2026-12-16 and was not measured. The H200 page labels its figures
  preliminary.

## How it works under the hood

Three pieces of code decide whether a replica starts, and how much of each GPU
is left for the cache. They were read at the tag, not from memory.

### Why a replica's cache is what is left

The budget is arithmetic. On one GPU the cache gets the card's memory times
the utilisation, less the weights that GPU holds, less any overhead you
measured, and never less than zero. The calculator computes it in
`kv_budget_per_gpu_bytes` in
[serving_calc.py](../examples/serving-calc/serving_calc.py), lines 112 to 114.
The table in the lab's report prints the same value as "left for the KV
cache". For 70B in BF16 on two 80 GiB cards, 80 x 0.90 is 72 GiB, less 65.19
GiB of weights, leaves 6.81 GiB. The 12.13 card works the same way: 24 x 0.90
less 14.19 GiB of weights leaves 7.41 GiB.

The engine does the same subtraction with its own numbers. In vLLM v0.35.0,
`gpu_memory_utilization` is 1.0 with the extensible KV cache on CUDA and ROCm,
and 0.92 otherwise. The source says "A lower value takes memory away from the
KV cache" ([cache.py, lines 220-236][vllm-cache]). Set `kv_cache_memory_bytes`
and the utilisation is ignored ([cache.py, lines 382-389][vllm-cache-bytes]).

The planning check is in [kv_cache_planning.py, lines 99-137][vllm-kvplan]. The
caller that builds the budget it compares ([lines 1410-1420][vllm-nullblock])
subtracts one block's bytes first. On the runner that block is the pool's null
block. The check raises the ValueError that names the longest context the
budget can serve. The runner set the cache to
128 MiB with `--kv-cache-memory-bytes`. The engine said 0.35 GiB was needed
for 8,192 tokens and 0.12 GiB was available, and the longest it could serve
was 2,688 tokens.

### What a rank holds when the degree passes the KV heads

Each rank holds a slice of the attention heads. The KV heads are split too,
but only while there are enough of them. The branch is the `QKVParallelLinear`
path in [linear.py at v0.35.0, line 1150][vllm-linear]. When the
tensor-parallel size is at least the number of KV heads, each rank keeps one
KV head, and `num_kv_head_replicas` is the degree divided by the KV heads.
Otherwise `num_kv_heads` is the KV heads divided by the degree. The `divide`
helper asserts exact divisibility, so the degree must divide the KV heads or
be a multiple of them.

For 70B there are 8 KV heads. At degree 8 each rank holds one head and 40,960
bytes of cache per token, as the table above shows. At degree 16 each rank
still holds one head, so the bytes per token per GPU stay at 40,960, and the
two ranks that share a head hold copies of it. The bytes per token stop
shrinking. The extra cards add all-reduce traffic over 16 ranks and buy only
the weight savings, which raise the 70B cache from 1,460,190 to 1,673,813
tokens (about 15%).

### Where the engine checks its cache

The engine checks the cache once, at startup, against these numbers. It does
not wait for the first request. A zero budget gives the message that there is
no memory for the cache blocks. A positive budget below what one request at
the configured `--max-model-len` needs gives the ValueError above.

The CPU platform supplies the same check with its own number. Its legacy
setting `VLLM_CPU_KVCACHE_SPACE`, an integer in GiB, becomes
`kv_cache_memory_bytes`, and `--kv-cache-memory-bytes` sets the same field
directly ([platforms/cpu.py, lines 357-361][x-platforms-cpu-py-lines-3]).
The message still says "Try increasing gpu_memory_utilization" when the cache
was set in bytes on CPU. Read the numbers in the message, not the hint.

## Production notes

> **In production:** size the loader's `limits.memory` from the measured
> `memory.peak` of its cgroup, plus a margin, and alert on `oom_kill`. Measure
> it at the tensor-parallel degree you will run, because every rank reads the
> model. A loader killed while the GPU is nearly empty is a host memory
> problem. The cgroup files are in [19.02][c1902].

> **In production:** set `--max-model-len` to the longest context you serve,
> not the model's maximum. The cache is sized for that setting, so headroom
> you do not need is memory the cache does not get. See [12.13][c1213].

> **In production:** put the tensor-parallel rule in the capacity script, so a
> degree that fails the divisibility or KV head test is refused before a
> Deployment is applied. Chapter [12.19][c1219] plans fleet
> capacity and reuses the rule.

> **In production:** do not plan 16-way tensor parallelism for a model with 8
> KV heads to gain cache. Past the KV head count the bytes per token per GPU
> stop falling, so each extra rank adds cache only through the weights it
> frees: 16 GPUs instead of 8 gave the 70B model about 15% more tokens for
> twice the hardware, and each rank adds collectives. Use the degree that fits
> the weights, then add replicas.

> **In production:** request whole nodes' worth of GPUs for tensor parallelism,
> and let a multi-node group be one object. A LeaderWorkerSet owns that group
> ([12.15][c1215]).

> **In production:** check the node's NVLink before the replica lands. A
> tensor-parallel group on cards without NVLink pays for every all-reduce over
> PCIe or the network. Chapter [12.20][c1220] builds the acceptance gate and
> cites the suite (`dcgmi diag`, `nvbandwidth`, `nccl-tests`) that shows
> whether the GPUs reach each other at NVLink speed.

> **In production:** a lower `--gpu-memory-utilization` is a deliberate margin
> for something else on the card. It is not a fix for an out-of-memory error.
> On CUDA with the extensible cache, lowering it takes memory from the cache.

> **In production:** re-read the vendor pages when you buy. The figures here
> are dated 2026-12-16 and were not measured. Capacity, bandwidth and link
> speeds change by model and revision.

## Quick Reference

In the commands below, `$calc` is set as in the lab, from the `full-guide/`
folder:

```bash
CALCDIR=examples/serving-calc
calc="python3 -I $CALCDIR/serving_calc.py"
```

Print the memory and decode ceiling for one setup:

```bash
$calc report llama-3.1-70b --tp 4 | sed -n '3,7p'
```

List the tensor-parallel degrees a model accepts:

```bash
$calc tp llama-3.1-70b --limit 16
```

Show the bytes a split puts on a link in one decode step:

```bash
$calc wire llama-3.1-70b --batch 32 --pp 2
```

Triage a Pod that restarted, by its last termination reason and exit code:

```bash
kubectl -n "$NS" get pod "$POD" -o json | jq -c '.status.containerStatuses[0] | {restartCount, lastState: (.lastState.terminated | {reason, exitCode})}'
```

A Pod fragment for a two-GPU engine. It is part of a Pod spec, so it has no
`kind:` line. The baseline fields are from [01.01][c0101] and [05.02][c0502]:

```yaml
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: <the numeric UID the image declares>
    runAsGroup: <its GID>
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: engine
      image: <image pinned by digest>
      args:
        - --tensor-parallel-size
        - "2"
        - --max-model-len
        - "8192"
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          nvidia.com/gpu: 2
        limits:
          nvidia.com/gpu: 2
          memory: <from measured memory.peak, plus margin>
      volumeMounts:
        - name: tmp
          mountPath: /tmp
        - name: shm
          mountPath: /dev/shm
  volumes:
    - name: tmp
      emptyDir: {}
    - name: shm
      emptyDir:
        medium: Memory
        sizeLimit: <size>
```

The `--max-model-len` value and the memory placeholders are for the reader to
replace. The GPU count must match the tensor-parallel degree the engine is
started with, here 2. The shared-memory volume is in memory, so `sizeLimit`
bounds it, and the Pod does not need `hostIPC`.

Checklist before a multi-GPU replica is applied:

- The degree divides the attention heads, and divides or is a multiple of the
  KV heads.
- The weights per GPU leave a positive budget at the utilisation you chose.
- `--max-model-len` is the longest context you serve.
- The memory limit comes from a measured `memory.peak`, with a margin.
- The Pod has the baseline, no `hostIPC`, and `/dev/shm` as a sized memory
  volume.
- The node's GPU links were checked (`nvidia-smi topo -m`, and the suite 12.20
  cites), and the group is one object.

## Test your understanding

1. A 70B model in BF16 on 80 GiB cards. Which tensor-parallel degrees serve it
   at `--max-model-len 8192`, and why not 3?

    <details><summary>Show answer</summary>

    Degree 1 leaves no room: the weights are 130.39 GiB on one card, and the
    cache gets 0.00 GiB. Degrees 2, 4 and 8 serve it, and so does 16, but 16
    gains weight room only (question 5). Degrees 32 and 64 also pass the head
    rules and are not useful here. Degree 2 is the smallest, with 6.81
    GiB per GPU and 5.4 sequences of 8,192 tokens. Degree 3 is refused
    because the model has 64 attention heads, and 64 is not divisible by 3
    ([model.py, line 1687][vllm-model]).

    </details>

2. A Pod is `OOMKilled`, and the GPU shows about 10% in use. What ran out, and
   what is the fix?

    <details><summary>Show answer</summary>

    The container's memory limit ran out in host RAM, not on the GPU. That is
    why the status is `OOMKilled` with exit code 137 ([Kubernetes memory
    limits][k8s-memory]). The GPU can be nearly idle because the limit is on
    host RAM, not on the card. Fix `limits.memory` from the measured
    `memory.peak`, plus a margin. Raising `--gpu-memory-utilization` does
    nothing here.

    </details>

3. The engine exits with `Error` and exit code 1, and its log says the KV
   cache is needed. Name three fixes, cheapest first. Why is lowering
   `--gpu-memory-utilization` the wrong fix on CUDA with the extensible cache?

    <details><summary>Show answer</summary>

    The cheapest fix is a smaller `--max-model-len`, set to the longest context
    you serve. Next, give the cache more memory: a larger
    `--kv-cache-memory-bytes`, or a degree or card that leaves more per GPU.
    Lowering utilisation is wrong on CUDA because the extensible cache defaults
    to 1.0, and a lower value takes memory away from the cache ([cache.py,
    lines 220-236][vllm-cache]).

    </details>

4. Why does tensor parallelism stay inside a node, while pipeline parallelism
   can cross one?

    <details><summary>Show answer</summary>

    One decode step of 70B at batch 32 and two stages shows the cost. Tensor
    parallelism sends 160 all-reduces and 83.9 MB. Pipeline parallelism hands
    over 0.52 MB. Over a 400 Gb/s NIC that is 1.678 ms against 0.010 ms. The
    all-reduce is the traffic that must stay on NVLink.

    </details>

5. A model has 8 KV heads, and you run it at tensor-parallel degree 16. What
   happens to the cache per GPU?

    <details><summary>Show answer</summary>

    The 8 KV heads each keep one rank. At degree 16 two ranks hold each head, so
    the bytes per token per GPU stay at 40,960, the same as at degree 8. The
    extra cards add collectives and only the weight savings: the cache grows
    from 1,460,190 to 1,673,813 tokens, about 15%, for twice the hardware.

    </details>

6. The decode ceiling for the JAX Scaling Book's example is 2.54 ms, and the
   page quotes about 2.5 ms. What does the ceiling leave out?

    <details><summary>Show answer</summary>

    The ceiling counts memory traffic only: (4 x 819.2e6 + 30e9) / (16 x 8.2e11)
    is 2.54 ms. It leaves out compute, collective latency, kernel launches and
    the host's scheduling and sampling. A real step is longer than the floor.

    </details>

7. A vendor example uses `--ipc=host`. Which Pod Security level refuses the
   Pod form of it, `hostIPC: true`? What gives the engine shared memory without
   the host IPC namespace? Where does `IPC_LOCK` stand at Baseline, and where
   is a namespace above `restricted` recorded?

    <details><summary>Show answer</summary>

    Baseline refuses `hostIPC: true`, and Restricted inherits that rule. The
    control is an `emptyDir` with `medium: Memory` at `/dev/shm`, sized with
    `sizeLimit`. `IPC_LOCK` is not in Baseline's allowed capabilities, so
    Baseline refuses it too, and a Pod that adds it needs a `privileged`
    namespace. A namespace above `restricted` takes an entry in the registry
    with a reason and an expiry, as [05.09][c0509] teaches. This answer is
    cited from the Pod Security Standards page, and no Pod was refused for it in
    this lab.

    </details>

### Answers

Each answer is in the fold-out under its question.

## Further reading

- Shoeybi et al., Megatron-LM, [arXiv 1909.08053][megatron]. The
  tensor-parallel layer and its two all-reduces in the forward path.
- Narayanan et al., PTD-P, [arXiv 2104.04473][ptd-p]. Tensor parallelism
  inside a node and pipeline parallelism across nodes.
- vLLM, [parallelism_scaling.md at v0.35.0][vllm-parallel], the sizing rule
  and the GPUDirect RDMA example.
- vLLM, [optimization.md at v0.35.0][vllm-opt], preemption and the knobs that
  trade it.
- JAX Scaling Book, [All About Transformer Inference][jax], the KV cache
  formula and the decode lower bound.
- Dubey et al., The Llama 3 Herd of Models, [arXiv 2407.21783][llama3], Table
  3 for the model shapes.
- Hugging Face, [Llama 3.1 blog][hf-llama31], the weight and KV cache examples
  the calculator reproduces.
- NVIDIA data center pages for the [H100][nv-h100], [A100][nv-a100],
  [L40S][nv-l40s] and [H200][nv-h200]. The H200 page is preliminary.
- NVIDIA, [supported MIG profiles][mig], from the MIG user guide.
- Kubernetes, [Pod Security Standards][pss], the Baseline rules for `hostIPC`
  and capabilities.
- Kubernetes, [assign memory resources to
  containers][x-assign-memory-resources-], the memory limit and the OOMKilled
  status.
- Betsy Beyer, Chris Jones, Jennifer Petoff and Niall Murphy (eds.), Site
  Reliability Engineering: How Google Runs Production Systems, O'Reilly, 2016.
  Chapter 12, "Effective Troubleshooting", on forming a hypothesis and
  testing it against evidence, which is what the triage table does with an
  exit code.

[hf-llama31]: https://huggingface.co/blog/llama31
[nv-h100]: https://www.nvidia.com/en-us/data-center/h100/
[nv-l40s]: https://www.nvidia.com/en-us/data-center/l40s/
[vllm-cache]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/config/cache.py#L220-L236
[llama3]: https://arxiv.org/abs/2407.21783
[vllm-linear]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/model_executor/layers/linear.py#L1150
[vllm-model]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/config/model.py#L1687
[megatron]: https://arxiv.org/abs/1909.08053
[vllm-parallel]: https://github.com/vllm-project/vllm/blob/v0.35.0/docs/serving/parallelism_scaling.md
[k8s-memory]: https://kubernetes.io/docs/tasks/configure-pod-container/assign-memory-resource/#exceed-a-container-s-memory-limit
[c1901]: ../19-running-kubernetes-yourself/01-kubelet-configuration-and-eviction.md
[k8s-gpu]: https://kubernetes.io/docs/tasks/manage-gpus/scheduling-gpus/
[vllm-kvplan]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/v1/core/kv_cache_planning.py#L99-L137
[vllm-nullblock]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/v1/core/kv_cache_planning.py#L1410-L1420
[pytorch-alloc]: https://github.com/pytorch/pytorch/blob/v2.15.0/c10/cuda/CUDACachingAllocator.cpp#L2065
[vllm-maxlen]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/config/model.py#L2920-L2949
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[mig]: https://docs.nvidia.com/datacenter/tesla/mig-user-guide/supported-mig-profiles.html
[c1213]: 13-operating-an-inference-engine.md
[c1215]: 15-inference-routing-and-multi-host-serving.md
[c1202]: 02-gpus-and-accelerators.md
[c0101]: ../01-core-workloads/01-pods.md
[c0502]: ../05-security/02-pod-security.md
[c0509]: ../05-security/09-running-security-on-a-platform-team.md
[c1216]: 16-sharing-a-gpu-fleet.md
[c1219]: 19-planning-an-llm-serving-fleet.md
[c1220]: 20-bringing-a-gpu-node-into-service.md
[c0206]: ../02-networking/06-network-policies.md
[vllm-cache-bytes]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/config/cache.py#L382-L389
[vllm-hint]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/v1/core/kv_cache_planning.py#L64-L95
[c0101b]: ../01-core-workloads/01-pods.md#baseline
[c0103]: ../01-core-workloads/03-resources-and-qos.md
[c1212]: 12-gpu-fleet-operations.md
[c1902]: ../19-running-kubernetes-yourself/02-cgroups-throttling-and-pressure.md
[c1213p6]: 13-operating-an-inference-engine.md#part-6-real-vllm-on-cpu-on-a-runner
[ptd-p]: https://arxiv.org/abs/2104.04473
[vllm-opt]: https://github.com/vllm-project/vllm/blob/v0.35.0/docs/configuration/optimization.md
[nv-h200]: https://www.nvidia.com/en-us/data-center/h200/
[nv-a100]: https://www.nvidia.com/en-us/data-center/a100/
[nv-cx7]: https://www.nvidia.com/en-us/networking/infiniband-adapters/
[k8s-emptydir]: https://kubernetes.io/docs/reference/storage/volume-types/#emptydir
[vllm-worker]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/v1/worker/gpu_worker.py#L1216
[vllm-conserve]: https://docs.vllm.ai/en/latest/configuration/conserving_memory/
[x-nccl-perf]: https://github.com/NVIDIA/nccl-tests/blob/master/doc/PERFORMANCE.md
[x-zero]: https://arxiv.org/abs/1910.02054
[x-fsdp]: https://arxiv.org/abs/2304.11277
[x-seqpar]: https://arxiv.org/abs/2205.05198
[x-gshard]: https://arxiv.org/abs/2006.16668
[x-sriov]: https://github.com/k8snetworkplumbingwg/sriov-network-device-plugin
[x-rdma-plugin]: https://github.com/Mellanox/k8s-rdma-shared-dev-plugin
[x-netop]: https://docs.nvidia.com/networking/display/cokan10/network+operator
[x-efa]: https://docs.aws.amazon.com/eks/latest/userguide/node-efa.html
[x-nccl-env]: https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html
[mig-op]: https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/gpu-operator-mig.html
[lab-1213]: ../examples/security-lab/labs/12-13-vllm.sh
[lab-1217]: ../examples/security-lab/labs/12-17.sh
[lab-1217v]: ../examples/security-lab/labs/12-17-vllm.sh
[evidence]: ../examples/security-lab/evidence/12-17.txt
[calc]: ../examples/serving-calc/
[qwen-config]: https://huggingface.co/Qwen/Qwen2.5-7B-Instruct/blob/a09a35458c702b33eeacc393d103063234e8bc28/config.json
[nvidia-inference]: https://developer.nvidia.com/blog/mastering-llm-techniques-inference-optimization/
[jax]: https://jax-ml.github.io/scaling-book/inference
[run-b1]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49830668464
[run-b2]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49831756155
[run-b3]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49832878227
[run-b4]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49836792004
[run-b5]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49837859549
[run-b6]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49852232522
[run-b7]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49853207003
[run-c1]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49831875188
[run-c2]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49836336178
[run-c3]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49838208838
[run-c4]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49838421833
[x-vllm-distributed-utils-p]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/distributed/utils.py#L143-L147
[x-vllm-discussion-1041]: https://github.com/vllm-project/vllm/discussions/1041
[x-vllm-issue-4232]: https://github.com/vllm-project/vllm/issues/4232
[x-arxiv-2411-02355]: https://arxiv.org/abs/2411.02355
[x-platforms-cpu-py-lines-3]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/platforms/cpu.py#L357-L361
[x-assign-memory-resources-]: https://kubernetes.io/docs/tasks/configure-pod-container/assign-memory-resource/

[c1222]: 22-collectives-parallelism-and-the-gpu-fabric.md
[c1222-rdma]: 22-collectives-parallelism-and-the-gpu-fabric.md#the-pod-side-of-rdma
[c1222-nccl]: 22-collectives-parallelism-and-the-gpu-fabric.md#nccl-variables-that-matter
