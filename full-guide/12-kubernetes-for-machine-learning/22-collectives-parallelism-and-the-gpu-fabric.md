# 22: Collectives, parallelism and the GPU fabric: the arithmetic and the Pod

> A collective is bytes over a link plus a delay per hop. Parallelism picks
> the collective, and the Pod asks for the device by name.

**Estimated time:** ~30 min read · ~10 min hands-on (the lab is scripted:
about 2 minutes of script, and the runner job took about 3 minutes)

**Prerequisites:**

- [12.04][c04]: all-reduce in the training group
- [12.11][c11]: the device plugin API; this lab needs only a status patch,
  not the fake plugin
- [12.12][c12]: the torch image recipe and `GLOO_SOCKET_IFNAME`
- [12.13][c13]: memory arithmetic for one card
- [12.15][c15]: tensor and pipeline parallelism as reading
- [12.17][c17]: the serving arithmetic, which this chapter does not repeat
- [12.20][c20]: the busbw gate
- [05.02][s02]: Pod Security levels
- [01.01][p01]: the baseline

**You'll know after this:**

- work out the bytes a ring all-reduce sends per rank, the busbw factor that
  goes with it, and what the factor means at 2 and at 4 ranks
- work out the bytes on the wire per step from the parameter count, and say
  when the network sets the step time
- name the collective each parallelism strategy calls, and say whether its
  traffic stays inside a node
- work out memory per parameter by ZeRO stage, FLOPs to wall-clock, and MFU
- say which Pod Security level an `IPC_LOCK` or `hostNetwork` Pod needs, and
  what registry entry that costs
- say what a `hostNetwork` Pod and a Multus secondary network leave outside
  NetworkPolicy
- say what each named NCCL variable does, and handle `NCCL_DEBUG=INFO`
  output as internal

<!-- tags: ml, distributed-training, nccl, gpu, rdma, pod-security,
networkpolicy, multus, security -->

## Why this exists

A training job spends part of each step waiting on a collective, and a
serving job with several GPUs does the same. Two questions decide whether
that wait is short and whether the Pod that owns the device is safe: how many
bytes cross which link, and what the Pod was allowed to do to get the device.

This chapter answers both with arithmetic and a Pod specification. It does not
run a fabric. The lab runs gloo on CPU over the Pod network, so it cannot show
NCCL's algorithms, NVLink, InfiniBand, RoCE or GPUDirect RDMA. What it does
show is a CPU ring whose busbw follows the nccl-tests factor, and the Pod rules
that a fabric Pod meets at admission. Where a claim comes from a source and not
from the lab, the text says so.

Two later chapters build on this arithmetic: [12.24][c24], observing training
and GPU efficiency, which links to the MFU definition here, and
[12.25](25-placing-and-feeding-large-training-jobs.md), topology-aware
placement. Serving a model on several GPUs is not repeated here; it is
[12.17][c17]'s.

## Mental model

Three ideas carry the rest of the chapter.

**A collective is bytes over a link, plus a delay per hop.** A large tensor is
limited by bandwidth. A small one is limited by how many hops it takes. NVIDIA
says of rings that "latency scales linearly with the number of GPUs", and that
double binary trees give full bandwidth with logarithmic latency [NCCL 2.4
post][nccl-blog]. A ring all-reduce over n ranks takes 2(n-1) steps, each
moving 1/n of the buffer (see the diagram below).

The nccl-tests busbw factor for all-reduce is 2(n-1)/n. It is applied to algbw
to compare the result with the link's peak [nccl-tests][nccl-perf]. The lab
reports an all-reduce factor of 1.00 for two ranks and 1.50 for four (steps 7
and 8), and the two-rank run has busbw equal to algbw.

**Parallelism picks the collective.** The strategy decides which collective
runs, and how often. Data parallel training all-reduces gradients, and DDP
buckets them so that each reduction can overlap the backward pass [DDP
docs][ddp]. Tensor parallelism runs two all-reduces in the forward pass and
two in the backward pass for each transformer layer [Megatron-LM
paper][megatron]. Sequence parallelism uses all-gathers and reduce-scatters in
place of those two all-reduces [sequence parallelism paper][sp]. Pipeline
parallelism sends one activation tensor between consecutive stages for each
microbatch [Megatron-LM paper][megatron]. Mixture-of-experts dispatch uses
AllToAll [GShard paper][gshard]. Megatron's takeaway is to use tensor
parallelism up to the number of GPUs in a server, then add pipeline
parallelism to scale past it [Megatron-LM paper][megatron].

**The Pod asks for a device by name, and the ask has a Pod Security cost.** A
device plugin advertises a named count on the node, and the Pod asks for it
under `limits`. The shared RDMA plugin advertises `rdma/<resourceName>`
([plugin][rdma-plugin]), and the Network Operator's quick start names its
resource `rdma/rdma_shared_device_a` ([quick start][netop-qs]). Kubernetes
treats an extended resource as an integer it does not interpret: it "does not
need to know what a dongle is" ([task][ext-res]). The lab patches eight onto a
node by hand, and the scheduler counts Pods against them (steps 10 and 11).

The name is not where the cost sits. The Network Operator's RDMA quick start
also adds `IPC_LOCK` to the container ([quick start][netop-qs]), the
capability that lets a process lock memory. The Pod Security Standards leave
`IPC_LOCK` out of the baseline set and disallow `hostNetwork` at baseline
([standards][psa]). The lab matches that. Both Pods are refused at baseline and
at restricted, and both run only in the namespace labelled privileged (steps
12 to 14). The non-root Pod with `IPC_LOCK` had the bit in its bounding set and
an empty effective set (step 13).

## Threats and controls

Each row is a way that a fabric Pod can widen what the cluster trusts. Each
control is either a lab step or is marked as reasoned.

| Threat | Control | Checked by |
|---|---|---|
| `IPC_LOCK` or `hostNetwork` lifts a namespace to privileged | Put the Pod in a namespace with a registry entry; see [05.09][s09] | Steps 12 to 14 |
| `hostNetwork` Pods sit outside NetworkPolicy on most plugins | Keep fabric Pods on the Pod network, and do not count on a policy for them | Steps 14 and [NetworkPolicy page][netpol] |
| RDMA on a Multus secondary network is outside NetworkPolicy | Covered in [12.12][c12], which shows it in step 29 | Not run here |
| A resource name alone grants no privilege | Restricted admits the resource-only Pod, so it asks for no capability | Step 11; not a test that the device works |
| `NCCL_DEBUG=INFO` output names interfaces and addresses | Treat the log as internal, and do not paste it into a public issue | Reasoned, not measured |

For `hostNetwork`, the NetworkPolicy page says that "behaviour for hostNetwork
pods is undefined". Its most common implementation ignores these Pods when it
matches selectors, and treats their traffic like any other traffic to the node
IP [NetworkPolicy page][netpol]. The lab's `hostNetwork` Pod has a `podIP`
equal to its `hostIP` (step 14), so a policy written for Pod addresses does
not describe it.

A Multus secondary network is outside NetworkPolicy too. [12.12][c12] shows
that in step 29, and the [multi-networkpolicy][mnp] project is the separate
API for it.

`NCCL_DEBUG` accepts `INFO` [NCCL environment page][nccl-env]. The interface
filters are `NCCL_SOCKET_IFNAME` and `NCCL_IB_HCA` [NCCL environment
page][nccl-env]. Reasoned from those variables, an `INFO` log names the
interfaces and addresses that NCCL selects. The lab captured no NCCL log, so
this row is not measured.

## Diagrams

### Ring all-reduce in 2(n-1) steps (ASCII)

```text
ring all-reduce, n = 4 ranks, buffer cut into 4 chunks (A to D)

  rank 0 -> rank 1 -> rank 2 -> rank 3 -> rank 0     (the ring)

phase 1, reduce-scatter: n - 1 = 3 steps
  each step, every rank sends one chunk right and adds the chunk
  it receives. After step 3, each rank holds the full sum of one
  chunk.

phase 2, all-gather: n - 1 = 3 steps
  each step, every rank sends its finished chunk right and copies
  the chunk it receives. After step 3, every rank holds all 4 sums.

total steps:       2 (n - 1) = 6
data sent by each: 2 (n - 1) / n x buffer = 1.5 x buffer   (n = 4)
```

### What crosses which link (Mermaid)

```mermaid
flowchart LR
  subgraph nodeA["Node A"]
    g0["GPU 0"] <-->|"NVLink or PCIe"| g1["GPU 1"]
    nicA["NIC"]
  end
  subgraph nodeB["Node B"]
    g2["GPU 0"] <-->|"NVLink or PCIe"| g3["GPU 1"]
    nicB["NIC"]
  end
  nicA <-->|"RoCE or InfiniBand, RDMA"| nicB
  podA["Pod, gloo"] <-->|"Pod network, sockets"| podB["Pod, gloo"]
```


## Collectives and what they cost

Training on many GPUs means that the ranks, one process per GPU, have to
exchange tensors on every step. An exchange that every rank joins together
is a collective. This section works out what the common collectives cost on
the wire, so you can tell when the network sets the pace of a step and when
the GPUs do.

The arithmetic uses four symbols throughout:

- `n` is the number of ranks.
- `S` is the size in bytes of the buffer that each rank reduces or gathers.
- `B` is the bandwidth of one link, in bytes per second.
- `alpha` is the fixed latency of one hop, in seconds.

Every number in this section is a cited figure, the output of the lab's
model, or arithmetic on one of those. None of it was measured on a GPU: the
lab's torch image is the CPU build. Where the model and a real run disagree,
the real run is right.

### The collectives, and which ones training issues

Five collectives matter here.

- **All-reduce.** Each rank starts with a buffer of S bytes. Each ends with
  the element-wise sum of all the buffers, so every rank holds the same
  result.
- **Reduce-scatter.** The same sum, but each rank keeps only its own 1/n
  slice of it.
- **All-gather.** Each rank starts with one 1/n slice and ends with all the
  slices, joined in rank order.
- **Broadcast.** One root rank sends its buffer to every other rank.
- **All-to-all.** Each rank sends a different piece to every other rank. A
  mixture-of-experts layer uses it to send each token to the rank that holds
  its expert. The [GShard paper][gshard] describes the split.

Data parallelism needs one of these on every step. Each rank holds a full
copy of the model, computes gradients on its own share of the batch, and
then all ranks must average those gradients before the optimizer step. That
is one gradient all-reduce per step, the size of the gradients.

PyTorch's `DistributedDataParallel` (DDP) does not wait for the whole backward
pass to finish. It groups the gradients into buckets, 25 MiB by default, and
starts a bucket's all-reduce once that bucket's gradients are ready. The
[DDP documentation][ddp] says that "gradient reduction of each bucket can
potentially overlap with backward computation". So part of the all-reduce
can run while the earlier layers are still computing their gradients. Only
that part can be hidden behind compute.

Other layouts use the rest. Tensor parallelism in [Megatron-LM][megatron]
all-reduces activations, and [sequence parallelism][sp] swaps those for
all-gathers and reduce-scatters. The [ZeRO paper][zero] counts a volume of
2 Psi per step for plain data parallelism and 3 Psi for stage 3, where Psi is
the parameter count.

### A cost model: ring and tree

A ring all-reduce cuts the buffer into n chunks of S/n bytes each. It runs in
two phases. In the reduce-scatter phase, each of the n-1 steps sends one
chunk to the next rank and adds the chunk that arrives from the previous
rank. In the all-gather phase, another n-1 steps pass the finished chunks
around the ring. That makes 2(n-1) steps in all. Each step moves one chunk of
S/n bytes out of every rank, so over the whole all-reduce each rank sends

    2(n-1) x S/n = 2(n-1)/n x S

bytes. The factor 2(n-1)/n is 1 at n = 2, 1.5 at n = 4 and 1.75 at n = 8, and
it approaches 2 as n grows. With a fixed latency per hop, the ring time is

    T_ring = 2(n-1) x alpha + 2(n-1)/n x S/B

The latency term grows with n, because each of the 2(n-1) steps pays alpha.
The bandwidth term barely grows: the factor is 1.75 at n = 8 and 1.97 at
n = 64.

A tree all-reduce sends the data up a tree and back down. Its depth is
about log2(n), so its latency term has about 2 ceil(log2 n) hops in place of
2(n-1).
NVIDIA's [NCCL 2.4 post][nccl-blog], dated 2019-02-04, puts the difference this
way: "The downside of rings is that latency scales linearly with the number of
GPUs". The same post says that double binary trees give "full bandwidth" with
logarithmic latency.

The tree model in `fabric_calc` uses the same bandwidth term as the ring and
a latency term of 2 ceil(log2 n) hops:

    T_tree = 2 ceil(log2 n) x alpha + 2(n-1)/n x S/B

The two formulas reproduce the ring and tree columns of the step 3 output
below to the printed digits. The model is not NCCL's tuner. NCCL makes its own
choice at run time, and that choice can differ from the one this model implies.
To see or force the algorithm NCCL uses, set `NCCL_ALGO`. Its documented values
include Ring and Tree ([NCCL environment variables][nccl-env]).

At n = 2 the two formulas give the same time. Both latency terms are 2 alpha,
since 2(2-1) = 2 and 2 ceil(log2 2) = 2. Both bandwidth terms are 2(1)/2 x S/B,
which is S/B. With two ranks the choice of algorithm changes nothing in this
model.

The calculator `fabric_calc.py` and its tests `test_fabric_calc.py` are not
shipped as files. The lab script [labs/12-22.sh][lab-script] writes them from
two here-documents and deletes them on exit. To keep them, extract both from
the repository root into a directory of your own, and run every `python3`
command in this chapter from that directory:

```bash
S="$PWD/full-guide/examples/security-lab/labs/12-22.sh"
mkdir fabric-calc && cd fabric-calc
for f in fabric_calc test_fabric_calc; do
  sed -n "/^cat >$f.py <<'PY'/,/^PY\$/p" "$S" | sed '1d;$d' >"$f.py"
done
```

I extracted them this way and the 13 tests passed. Run the collective model
with these two commands:

```bash
python3 fabric_calc.py coll allreduce --n 64 --size 14e9 --link-gbs 50 --alpha-us 5
python3 fabric_calc.py coll allreduce --n 64 --size 64e3 --link-gbs 50 --alpha-us 5
```

<!-- gate: output -->
```
allreduce 1.4e+10 B on 64 ranks, 50 GB/s per link, 5 us per hop
  ring    551.880 ms   tree    551.310 ms   ideal S/B    280.000 ms
allreduce 6.4e+04 B on 64 ranks, 50 GB/s per link, 5 us per hop
  ring      0.633 ms   tree      0.063 ms   ideal S/B      0.001 ms
```

The first case is a 14 GB all-reduce across 64 ranks, with links at 50 GB/s
and 5 us per hop. 50 GB/s is the 400 Gb/s rate used later in this section.
The ideal column is S/B, the time to move S bytes once over one link with no
collective factor and no latency: 14e9 / 50e9 = 0.280 s. The ring takes
551.880 ms. That is the ideal time times 2(63)/64, which is 1.96875, plus
0.630 ms of latency. The tree takes 551.310 ms. Its bandwidth term is the same
as the ring's, and only the latency differs: 0.060 ms against 0.630 ms. At
this size the algorithm hardly matters.

The second case is 64 KB, and the picture changes. The bandwidth term is about
2.5 microseconds, so latency decides. The ring takes 0.633 ms and the tree
0.063 ms, about ten times faster. Small messages are where the tree earns its
place.

Bucket size sits between the two cases. At the 25 MiB DDP default, on the same
64 ranks and links, the bandwidth term is about 1.03 ms and the ring's latency
term is 0.63 ms. That is arithmetic on the same model. It is not in the lab
output, but it shows that latency is a real share of each bucket's cost.

The lab's pass and fail rules for these numbers are in
[chapter 12.20][c20]. This section does not restate their thresholds.

### algbw and busbw as nccl-tests defines them

nccl-tests reports two bandwidths for each run. The [nccl-tests performance
page][nccl-perf] defines them.

- **algbw** is the size divided by the time: algbw = S / t.
- **busbw** is "obtained applying a formula to the algorithm bandwidth to
  reflect the speed of the inter-GPU communication". So busbw = factor x algbw.

The factor depends on the collective and on n. The page gives these:

- AllReduce: 2(n-1)/n
- ReduceScatter and AllGather: (n-1)/n
- AlltoAll: (n-1)/n
- Broadcast and Reduce: 1

The page gives no factor for gather, scatter or send and receive, so this
section gives none for them.

For an all-reduce, the factor is the ring's per-rank traffic divided by S. So
busbw is 2(n-1)/n x S / t, which is the number of bytes each rank sends per
second. That is why the page says you can "compare it with the hardware peak
bandwidth, independently of the number of ranks used". For an all-reduce the
factor is 1 at n = 2, 1.5 at n = 4 and 1.75 at n = 8. A two-rank run therefore
reports the same number for algbw and busbw.

The step 2 run checks these factors and the ring model against published
figures and a simulation. It runs the 13 unit tests in `test_fabric_calc`.
By their names, `test_ring_simulation_moves_the_factor` simulates the ring,
and `test_nccl_tests_factors` and `test_two_ranks_busbw_is_algbw` check the
factors above. The factor command then prints the three values this section
uses.

Run both commands from the directory you extracted the two files into:

```bash
python3 -m unittest -v test_fabric_calc 2>&1 | tail -n 22
python3 fabric_calc.py factor allreduce 2; python3 fabric_calc.py factor allreduce 4; python3 fabric_calc.py factor allgather 4
```

<!-- gate: output -->
```
test_fit_recovers_alpha_and_bandwidth (test_fabric_calc.Model.test_fit_recovers_alpha_and_bandwidth) ... ok
test_ring_simulation_moves_the_factor (test_fabric_calc.Model.test_ring_simulation_moves_the_factor) ... ok
test_small_message_tree_wins_large_message_ties (test_fabric_calc.Model.test_small_message_tree_wins_large_message_ties) ... ok
test_bubble_formula (test_fabric_calc.Published.test_bubble_formula) ... ok
test_gpt2_16_bytes_per_parameter (test_fabric_calc.Published.test_gpt2_16_bytes_per_parameter) ... ok
test_llama3_flops (test_fabric_calc.Published.test_llama3_flops) ... ok
test_llama3_table_4_mfu (test_fabric_calc.Published.test_llama3_table_4_mfu) ... ok
test_mfu_two_ways_agree (test_fabric_calc.Published.test_mfu_two_ways_agree) ... ok
test_nccl_tests_factors (test_fabric_calc.Published.test_nccl_tests_factors) ... ok
test_two_ranks_busbw_is_algbw (test_fabric_calc.Published.test_two_ranks_busbw_is_algbw) ... ok
test_zero_communication_ratio (test_fabric_calc.Published.test_zero_communication_ratio) ... ok
test_zero_table_1_7_5b (test_fabric_calc.Published.test_zero_table_1_7_5b) ... ok
test_zero_table_1_larger_models (test_fabric_calc.Published.test_zero_table_1_larger_models) ... ok

----------------------------------------------------------------------
Ran 13 tests in 0.001s

OK

```

<!-- gate: output -->
```
allreduce busbw factor at n=2: 1.0000
allreduce busbw factor at n=4: 1.5000
allgather busbw factor at n=4: 0.7500
```

### Bytes on the wire per step, and when the network is the step time

The next example is a 7-billion-parameter model in bf16, which is 2 bytes per
parameter, trained data-parallel on 64 ranks with links at 400 Gb/s. The
[Llama 3 paper][llama3] reports a 400 Gbps RoCE cluster, and this section uses
that figure as an input. It is not a measurement of the lab.

The gradients are 7e9 x 2 bytes, so S = 14 GB. Plain data parallelism sends
2(64-1)/64 x 14 GB = 27.5625 GB per rank per step, which the output prints as
27.56 GB. At 400 Gb/s, or 50 GB/s, that is 551.25 ms. The output prints
551.2 ms. The wire line divides bytes by the link rate and leaves out the
latency term.

Stage 3 of ZeRO moves 3 Psi instead of 2 Psi. That is 3 x 0.984375 x 14 GB =
41.34 GB per rank, or 826.9 ms at the same rate. The ratio of 41.34 to 27.56
is 1.5, the figure the ZeRO paper gives for stage 3 against the baseline.

Compute is the other side of the comparison. The [Kaplan et al. paper][kaplan]
counts 6N floating-point operations per training token. The model here uses
8192 tokens per GPU per step, so a step needs 6 x 7e9 x 8192 = 3.44e14
operations. The MFU, which is the model FLOPs utilization defined in the [PaLM
paper][palm], is 0.4 of the dense BF16 peak. That peak is 989.5 TFLOPs. The
[H100 page][h100] lists 1,979 teraFLOPS for BF16 Tensor Core, marked "* With
sparsity", and the page was read on 2026-12-21. Halved, as that footnote
implies, the dense peak is 989.5, and the step's compute is
3.44e14 / (0.4 x 989.5e12) = 0.869 s.

The next command prints both sides of the comparison.

```bash
python3 fabric_calc.py wire --params 7e9 --dp 64 --nic-gbps 400
python3 fabric_calc.py step --params 7e9 --tokens-per-gpu 8192 --peak-tflops 989.5 --mfu 0.4 --dp 64 --nic-gbps 400
```

<!-- gate: output -->
```
  ZeRO stage 0:    27.56 GB sent per rank per step,    551.2 ms at 400 Gb/s
  ZeRO stage 3:    41.34 GB sent per rank per step,    826.9 ms at 400 Gb/s
  compute     869.3 ms   gradient all-reduce     551.2 ms   hidden behind backward at most     579.5 ms
  exposed communication       0.0 ms -> compute sets the step time
```

The output calls 579.5 ms the most the step can hide behind backward. That is
two thirds of the 869.3 ms compute. The script assumes that the backward pass
is two thirds of a step's compute, which follows from Kaplan et al. taking
the backward pass as "approximately twice the compute" of the forward pass.
It is an assumption of the model, not a measurement. The gradient all-reduce
takes 551.2 ms, which fits under the 579.5 ms. Nothing is exposed, so compute
sets the step time at 869.3 ms.

The script's single budget, the backward pass only, fits stage 0 only. It
is not the right budget for stage 3, which also gathers parameters in the
forward pass, and that gather overlaps the forward compute. Split stage 3's
41.34 GB (3 Psi) by phase. This is arithmetic by hand on the printed figures:

- Forward: one parameter gather of 1 Psi, which is 13.78 GB or 275.6 ms. The
  forward window is a third of 869.3 ms, which is 289.8 ms.
- Backward: a second parameter gather and the gradient reduce-scatter, 2 Psi
  together, which is 27.56 GB or 551.25 ms. The backward window is 579.5 ms.

Both phases fit at these inputs, each with about 5 percent to spare. That
margin is thin, and it assumes that each transfer overlaps its phase
perfectly. Real overlap is imperfect, so measure the step before you trust
the answer.

These changes flip the answer to network-bound:

- **Link rate.** At 200 Gb/s, or 25 GB/s, the stage 0 all-reduce takes
  27.5625 / 25 = 1.1025 s, or 1,102.5 ms. The part above 579.5 ms, which is
  523.0 ms, is then no longer hidden. This is a what-if on a cited input, not
  a measurement.
- **MFU.** Compute time falls as MFU rises. The all-reduce stops fitting once
  compute is below 826.8 ms (551.2 x 3 / 2), and that takes an MFU above about
  0.42. A faster kernel can do the same.
- **Tokens per GPU.** Halving the tokens to 4096 halves the compute to 434.7
  ms, so the hideable share falls to 289.8 ms. The all-reduce is then exposed
  by 261.4 ms (551.2 minus 289.8). Fewer tokens also change the batch the
  training sees, so this is a recipe choice as well as a timing one.
- **Bucket size.** The per-hop latency matters for small buckets, as the
  64 KB and 25 MiB cases above show. It does not matter for the 14 GB
  gradients here.

Every number in this subsection is arithmetic on cited or lab inputs. The lab
image is CPU-only, so none of these figures comes from a GPU run. Check them
against your own fabric before you use them for a capacity decision.


## Parallelism for training: what each one shards and sends

A training step moves data between GPUs in a few fixed patterns. Each
strategy splits one thing across the GPUs, and the split decides which
collective runs every step. This section names the split, the collective
and the volume for each strategy, and what that means for where the GPUs
have to sit.

In the table, psi is the number of model parameters. The data-parallel
and ZeRO rows count parameters, so the volume is per training step. The
model-parallel rows count activation tensors of size b x s x h, where b is
the microbatch size, s the sequence length and h the hidden size. Those
rows are per microbatch. RS is reduce-scatter and AG is all-gather.

| Strategy | What it shards | Collective | Volume | Where |
|---|---|---|---|---|
| DP | nothing, a full copy | all-reduce | 2 psi | across nodes |
| ZeRO 1 | optimizer states | RS + AG | 2 psi | across nodes |
| ZeRO 2 | + gradients | RS + AG | 2 psi | across nodes |
| ZeRO 3 | + parameters | RS + AG | 3 psi | across nodes |
| TP | each layer's matmuls | all-reduce | 4 x b x s x h per layer | inside NVLink |
| SP | activations, by sequence | AG + RS | replaces TP's | inside NVLink |
| PP | consecutive layers | send | b x s x h | across nodes |
| EP | experts | all-to-all | by routing | by placement |

Read the table with three questions in mind. What is split? What crosses
the wire each step? Does that traffic fit inside one server's NVLink
domain, or does it have to cross the network? An NVLink domain here is the
set of GPUs in one server. The GPUs in a Llama 3 server are connected by
NVLink, and everything between servers goes over the network instead
([Llama 3 paper][llama3]). On rack-scale systems such as the GB200 NVL72 the
domain spans several nodes and is exposed through a ComputeDomain, which is
Dynamic Resource Allocation (DRA). There the unit to hand out is the domain
and not the node. [12.12][c12] has the ComputeDomain pointer. The lab cannot
show it.

Put the most frequent collective on the fastest link. That is the reason the
table puts tensor parallelism inside a server and data parallelism across
servers. The next subsections take each family in turn.

### Data parallel and the bucketed all-reduce

Under data parallelism every rank holds a full copy of the model and works
on its own slice of the batch. After the backward pass the gradients are
summed across all ranks with an all-reduce. Every rank then applies the
same optimizer step, so the copies stay equal.

An all-reduce is two halves. The reduce-scatter sends about psi values per
rank, and the all-gather sends about psi more. That is where the 2 psi in
the table comes from. The ZeRO paper uses the same count for standard data
parallelism: a reduce-scatter of psi followed by an all-gather of psi
([ZeRO paper][zero]).

You do not have to wait for the whole backward pass before the traffic
starts. DDP groups gradients into buckets of 25 MiB by default
(`bucket_cap_mb`), and a bucket's all-reduce can run while the backward pass
is still computing the earlier layers ([DDP docs][ddp]; the cost of a bucket
is worked out in the previous section). The bucket is the unit of overlap, and
the overlap helps only while the network keeps up with the backward pass.

A data-parallel group that spans several servers sends its all-reduce over
the network. Its size is the number of replicas, not the number of GPUs in
one server.

### FSDP and ZeRO: what each stage shards

Plain data parallelism keeps the whole training state on every rank, 16 bytes
per parameter with mixed-precision Adam (the next section adds it up). ZeRO
removes the copies one piece at a time ([ZeRO paper][zero]).

ZeRO has three stages, and each one shards more of the state:

- Stage 1 shards the optimizer states. Gradients and parameters stay whole.
- Stage 2 also shards the gradients.
- Stage 3 also shards the parameters, so each rank holds only a slice of
  the model at rest.

The memory falls fast, because each stage divides a larger part of the 16
bytes by the number of ranks. The next section gives the figures for a 7.5B
model at 64 ranks from the paper's Table 1.

Stages 1 and 2 keep the traffic at 2 psi, the same as data parallelism.
You save memory for no extra bytes on the wire. Stage 3 adds a parameter
gather in the forward pass and another in the backward pass, which takes
the total to 3 psi. The paper puts that at "1.5x compared to the baseline".
The memory saving is large, and the traffic cost is the price of it.

PyTorch's Fully Sharded Data Parallel, FSDP, uses the names of a
`ShardingStrategy` enum instead of ZeRO stage numbers. The source is the
docstring in `torch/distributed/fsdp/api.py` at tag v2.15.0
([api.py][fsdp]).
The docstring names no ZeRO stage, so the mapping below is this chapter's
reading of the descriptions, not a statement from PyTorch:

- `FULL_SHARD` shards parameters, gradients and optimizer states. Read it as
  ZeRO stage 3, at 3 psi.
- `SHARD_GRAD_OP` shards gradients and optimizer states. Read it as ZeRO
  stage 2, at 2 psi.
- `NO_SHARD` replicates the model, which the docstring compares to PyTorch's
  DDP. Read it as plain data parallelism, at 2 psi.
- `HYBRID_SHARD` runs `FULL_SHARD` inside a node and replicates the model
  across nodes. The parameter gathers stay inside the node. Only the replica
  all-reduce crosses the network.

PyTorch's 2.15 documentation tells FSDP1 users to migrate to FSDP2, whose
entry point is `fully_shard` ([FSDP2 page][fsdp2]). Its `reshard_after_forward`
argument is the switch that matters for traffic. With `True`, the unsharded
parameters are freed after the forward pass and gathered again in the backward
pass, which is the 3 psi pattern of stage 3. With `False`, they stay in memory
after the forward pass and the backward gather is skipped, which is nearer
stage 2 and uses more memory. An integer reshards to a smaller group after the
forward pass. The page maps none of these to a ZeRO stage, so that mapping is
this chapter's reading.

`HYBRID_SHARD` is the choice that matches the table. It keeps the heavy
ZeRO-3 gathers inside one server and sends only the smaller gradient
reduction between servers. It has a cost in memory. The state is divided only
by the size of the in-node group, such as 8 on an 8-GPU server, and not by the
full data-parallel degree, so the 1.88 GB at DP 64 below does not apply to it.

Two cautions. First, the strategy you pick changes the traffic pattern, not
only the memory, so measure the step time after you change it. Second, a
sharded model saves memory on each rank but does not make the total work
smaller. Every rank still computes on its share of the batch.

### Tensor, sequence, pipeline and expert parallelism

Tensor parallelism splits each layer's weight matrices across GPUs. Every
layer then needs two all-reduces in the forward pass and two in the
backward pass, and each one moves a tensor of size b x s x h. Megatron-LM
describes this in its paper, and its first takeaway sets the placement:

> tensor model parallelism should generally be used up to degree g when
> using g-GPU servers, and then pipeline model parallelism can be used to
> scale up

([Megatron-LM paper][megatron]). Read "degree g"
as the number of GPUs in a server. The tensor-parallel group should fit in
one server, because its all-reduces run inside every layer, every step.

Sequence parallelism works on the activations that tensor parallelism
leaves whole. It splits them along the sequence dimension. It also swaps the
all-reduce for an all-gather and a reduce-scatter. The paper's `g` operator
is an all-gather in the forward pass and a reduce-scatter in the backward
pass ([sequence parallelism paper][sp]).
It runs alongside tensor parallelism, so it stays inside the server with it.

Pipeline parallelism gives each stage a block of consecutive layers. A
microbatch's activation of size b x s x h crosses from one stage to the next
in the forward pass, and its gradient crosses back. That is a point-to-point
send, not a collective. It is the form of parallelism that Megatron's
takeaway lets you scale across servers.

Pipeline parallelism has a cost that the traffic count does not show. Each
stage waits while the first microbatches fill the pipe and while the last
ones drain it. The idle fraction is (p-1)/m, where p is the number of
stages and m the number of microbatches. The Megatron paper says that "we
thus need m >> p" for the idle part to stay small
([Megatron-LM paper][megatron]).

The lab's calculator computes it. Its `bubble` subcommand for p = 16 and
m = 64 prints this line, from the recording of step 3:

<!-- gate: output -->
```
  bubble fraction (p-1)/m = 0.2344 at p=16, m=64
```

The arithmetic is 15 / 64, which is 0.234375. Sixteen stages with 64
microbatches leave a bit under a quarter of the time idle. Doubling m to
128 would bring the fraction to 15 / 128, about 0.117. That is why pipeline
runs use many microbatches per step.

Expert parallelism places different experts of a mixture-of-experts layer on
different GPUs. A token that the router sends to an expert on another GPU has
to travel there and back. The collective is an all-to-all. GShard describes
the all-to-all as splitting each participant's input along one dimension and
resharding it across the group
([GShard paper][gshard]).

The volume of an all-to-all depends on how many tokens the router sends
across the group, so the table gives no fixed size for it. Where the group
sits depends on placement. If all the experts of a layer fit in one server,
the all-to-all stays on NVLink. If they do not, it crosses the network.

Llama 3 is a published run that uses tensor, pipeline and data parallelism
together. Table 4 of its paper lists 8,192 GPUs with TP 8, PP 16 and DP 64.
Check the product: 8 x 16 x 64 is 8,192. The tensor group is one 8-GPU
server, so the pipeline and data groups must span servers. The paper reports
430 TFLOPs per GPU for this row, which is 43% BF16 MFU
([Llama 3 paper][llama3]).

Expert parallelism is not in the Llama 3 row. It matters for
mixture-of-experts models, where the placement of the experts sets where the
all-to-all runs.

### What the platform must give each one

The strategies above change what the platform has to provide. Four things
come up on every training cluster.

A whole node for the tensor group. A tensor-parallel group of 8 is one
8-GPU server on the systems this chapter measures, so the scheduler must hand
all eight GPUs of a node to the same group. On NVL72-class systems the NVLink
domain spans several nodes, so the unit is the ComputeDomain, not the node. If a Pod asks for fewer GPUs, the group splits across two
servers and its all-reduces leave NVLink. The request for a full node is
the `nvidia.com/gpu: 8` line in
[12.17][c17].

Gang scheduling. A job with 8,192 GPUs makes no progress until every rank
is running, because each collective waits for all of its members. If the
scheduler starts some ranks and holds the rest back, the started ranks sit
at the first all-reduce and their GPUs do nothing. Gang scheduling starts
the whole group or none of it. The mechanism is in
[12.03][c03].

Kueue queues. A training job of this size should wait in a queue with a
quota, not take whatever part of the fleet is free. Kueue admits the whole
job against a `ClusterQueue` quota, and the job runs when the quota allows
it. The queue set-up is in [12.03][c03], and sharing and preemption are in
[12.16][c16].

Topology-aware placement. Which node a rank lands on decides whether its
traffic crosses the top-of-rack switch or stays inside the server. The
scheduler has to place ranks with that in mind, not only count GPUs. Placing
ranks by topology is covered in chapter
[12.25](25-placing-and-feeding-large-training-jobs.md).

The short version: tensor groups need a whole server, data groups cross
servers, and the job needs gang admission and a queue.

## Sizing a training job

Before you rent a single GPU, a training job has three numbers you can work
out: the memory each GPU needs, the floating-point operations the run takes,
and how long the run lasts at the throughput you expect. This section gives
the arithmetic for each. The lab computes the same numbers with a short
script, `fabric_calc.py`, and its unit tests check the results against
published figures and a simulation.

The checks on these numbers are the 13 unit tests that the section on
collectives ran: the `Published` class compares a result with a paper, and the
`Model` class checks the fit and the ring simulation. Their output is in the
section on collectives. The sections below take the three estimates in
order: memory, FLOPs and wall-clock.

### Memory per parameter, and what each stage divides

Mixed-precision Adam keeps 16 bytes for every parameter. Two bytes hold the
fp16 parameter, two hold the fp16 gradient, and 12 hold the optimizer state:
an fp32 copy of the parameter, the momentum and the variance, at 4 bytes
each. So the total is 2 + 2 + 12 = 16 bytes per parameter. The ZeRO paper
uses this count, and it says that GPT-2 with 1.5 billion parameters needs
"at least 24 GB" at this rate, which is 1.5e9 x 16 bytes
([ZeRO paper][zero]).

Data parallelism copies all of that state onto every GPU. ZeRO removes the
copies in three steps, and each step divides one more part across the Nd
data-parallel ranks:

- Stage 1 divides the optimizer state. The parameters and gradients
  stay whole.
- Stage 2 also divides the gradients.
- Stage 3 also divides the parameters.

Stage 0 is plain data parallelism, with nothing divided. The paper's
Table 1 shows the effect for a 7.5 billion parameter model at Nd = 64: 120 GB
at baseline, 31.4 GB at stage 1, 16.6 GB at stage 2 and 1.88 GB at stage 3.
The lab's `mem` command computes the same four rows:

```bash
python3 fabric_calc.py mem --params 7.5e9 --dp 64
```

<!-- gate: output -->
```
  stage 0:    120.00 GB per GPU at DP=64
  stage 1:     31.41 GB per GPU at DP=64
  stage 2:     16.64 GB per GPU at DP=64
  stage 3:      1.88 GB per GPU at DP=64
```

The script prints 120.00, 31.41, 16.64 and 1.88 GB. The paper rounds the
same values to 120, 31.4, 16.6 and 1.88. Read every row as a floor.
Activations, communication buffers and allocator fragmentation are not in
these numbers, and a real run needs room for them on top.

The stage that saves the most memory also sends the most bytes: 3 Psi at
stage 3 against 2 Psi at stages 0 to 2 (the previous section, and the `wire`
output in the section on collectives). Weigh the two costs together. PyTorch's
FSDP names its strategies differently from ZeRO's stages, and the mapping is
in the section on parallelism.

### FLOPs: 6 x parameters x tokens

Kaplan et al. estimate the compute of training from the non-embedding
parameter count N. They write "6N floating point operators per training
token", counting the backward pass as about twice the forward pass, and so
the whole run is about 6 x N x (training tokens) ([Kaplan et al.][kaplan]).
They leave out the terms that depend on the context length, so treat the
result as an estimate.

Llama 3 gives its own total for the 405 billion parameter model trained on
15.6 trillion tokens: "3.8 x 10^25 FLOPs"
([Llama 3 paper][llama3]). The same
rule gives 6 x 405e9 x 15.6e12 = 3.79e25, which agrees with the paper's
figure. The lab's `train` command prints that product and then the time it
takes on 16,384 GPUs:

```bash
python3 fabric_calc.py train --params 405e9 --tokens 15.6e12 --gpus 16384 --peak-tflops 989.5 --mfu 0.4
```

<!-- gate: output -->
```
  3.79e+25 FLOPs; 5.85e+06 s = 67.7 days on 16384 GPUs at 40% of 989.5 TFLOPs
```

The 67.7 days come from the 40 percent in the command. That 40 percent is an
input you choose, not a measurement. The next subsection explains where
such a figure comes from, and what the paper's figures say about it.

### Wall-clock, and MFU defined once

Model FLOPs utilization (MFU) is the number that turns a FLOP count into a
run time. PaLM defines it as the ratio of the observed throughput, in tokens
per second, to the theoretical maximum throughput of the system at peak
FLOPs. The theoretical maximum counts only the forward and backward
operations. It does not count rematerialization, which is work the run does
again to save memory
([PaLM paper][palm]).

Hardware FLOPs utilization (HFU) is the counterpart that does count that
extra work. PaLM reports both. For PaLM 540B it gives 46.2% MFU and 57.8%
HFU. The gap between the two is the recomputation the run chose to do, so
the two numbers are not interchangeable.

The peak used in this chapter is the dense figure for an H100 SXM with BF16,
989.5 TFLOPs. NVIDIA's page quotes 1,979 teraFLOPS for that format, but that
figure assumes sparsity ([NVIDIA H100 page][h100], read 2026-12-21), and the
dense number is half of it, as the page's sparsity footnote implies.
Every MFU in this chapter uses 989.5 as its denominator.

Llama 3's Table 4 gives per-GPU throughput for three setups. Dividing each
throughput by 989.5 gives the MFU that the table's own numbers imply:

| Setup | TFLOPs per GPU | MFU printed | MFU from 989.5 |
|---|---|---|---|
| 8,192 GPUs, TP 8, PP 16, DP 64 | 430 | 43% | 43.5% |
| 16,384 GPUs, TP 8, PP 16, DP 128 | 400 | 41% | 40.4% |
| 16,384 GPUs, CP 16, sequence 131,072 | 380 | 38% | 38.4% |

The printed MFU values are 43, 41 and 38 percent. The computed values are
43.5, 40.4 and 38.4. The TFLOPs column looks rounded, so the test
`test_llama3_table_4_mfu` allows a difference of one percentage point.
The check on the total, `test_llama3_flops`, passes as well.

The wall-clock figure follows from the same ratio. Use the formula

```text
seconds = FLOPs / (GPUs x MFU x peak FLOPs per GPU)
```

and the 67.7 days above is that formula with 16,384 GPUs, 40 percent and
989.5 TFLOPs. It is arithmetic only. It is not a claim about how long Meta's
run took, and it is not a forecast for your cluster. Use your own measured
tokens per second to replace the assumed 40 percent.

MFU is defined once, here. Later chapters link to this definition and do
not restate it. When a later chapter reports a utilization figure, check
which of the two ratios it means, MFU or HFU.

### Serving on N GPUs is in 12.17

The arithmetic for serving a model across several GPUs is a different sum,
and it is not covered here. The weights are divided across the
tensor-parallel degree, the KV cache depends on the number of KV heads, the
decode rate has a ceiling, and an engine under load preempts requests. Chapter
12.17 works through each of these with its own measurements. Read it before
you size a serving fleet
([Serving a model on several GPUs][c17]).

## The Pod side of RDMA

A Pod does not see an RDMA device just because the node has one. Three
things have to line up. A component on the node advertises the device as an
extended resource. The Pod asks for that resource by name. And the Pod's
security settings allow what the RDMA stack needs in order to lock memory.
This section takes each in turn and says what the admission rules do with
each ask. The Pods and the captured output are in Part C of the lab, steps 10
to 14, and this section points there instead of repeating them.

The lab runs on one kind node with no RDMA hardware. It advertises eight
units of `rdma/rdma_shared_device_a` by hand, so it tests the Pod side only:
what the scheduler counts and what admission accepts. It does not show that a
real RDMA job runs.

### Who advertises the device

Something on the node has to publish a device to the kubelet before a Pod can
ask for it. Four advertisers come up on GPU clusters, and each one names its
resource differently.

- **RDMA shared device plugin** ([project][rdma-plugin]). It reads a
  `configList`. Each entry has a `resourceName`, an `rdmaHcaMax` that caps how
  many Pods can share the device, and `selectors` such as `ifNames`. It
  advertises `rdma/<resourceName>`. Its README shows only the resource under
  `limits`. The example Pod it links ([test-hca-pod.yaml][rdma-example])
  adds `IPC_LOCK`, as the Network Operator quick start does.
- **SR-IOV network device plugin** ([project][sriov-plugin]). It reads a
  `resourceList`. Each entry has a `resourceName` with no special characters
  (hyphens included), `selectors`, and `isRdma: true` to mount the RDMA
  resources. The advertised name carries a `resourcePrefix`, which defaults
  to `intel.com`.
- **NVIDIA Network Operator** ([release notes][netop-rn]). Version v26.10.0
  supports Kubernetes 1.37. Its [quick start][netop-qs] enables the RDMA
  shared device plugin by listing `rdmaSharedDevicePlugin` in the
  `NicClusterPolicy` (the fragment below). It is one of two sources here that
  show `IPC_LOCK` in a Pod, the other being the plugin's example Pod. It sets
  no `hostNetwork`.
- **AWS EFA device plugin** ([EKS page][efa]). It exposes
  `vpc.amazonaws.com/efa` as an integer extended resource, one device per
  Pod. From Kubernetes 1.34 the EFA DRA driver is the other route, and
  [12.11][c11] covers the DRA model. The page names no `IPC_LOCK` and no
  `hostNetwork`.

The Network Operator's `NicClusterPolicy` carries the shared plugin's config
as a JSON string. This fragment has no `kind:` and is not applied. It shows
where the resource name in the lab comes from.

```yaml
# fragment of the quick start's NicClusterPolicy, spec.rdmaSharedDevicePlugin
rdmaSharedDevicePlugin:
  config: |
    {
      "configList": [{
        "resourceName": "rdma_shared_device_a",
        "rdmaHcaMax": 63,
        "selectors": {"ifNames": ["ens1f0"]}
      }]
    }
```

The lab runs none of these. It copies the name `rdma/rdma_shared_device_a`
and advertises it with a status patch, the route the Kubernetes task on
[extended resources][ext-res] describes: a PATCH of the node's `/status`
under `capacity`, with an integer amount. The lab also writes `allocatable`,
which is what the scheduler subtracts from. Step 10 has the command.

### What the Pod asks for

**The resource.** A Pod asks for a device in `resources`, the same field it
uses for CPU and memory, as an integer. The lab's Pods set it under `limits`
only. After the Pod was admitted, `kubectl describe node` showed one unit
under both requests and limits (step 11), so the request took the value of
the limit. The Network Operator's quick start sets both.

**`IPC_LOCK` and the memlock limit.** RDMA registers memory with the NIC, and
registered memory has to be pinned. The NCCL troubleshooting page says that an
`ibv_reg_mr` failure, printed as "NCCL WARN Call to ibv_reg_mr failed", is
fixed by removing "the user limits on registering pinned memory", with
`* soft memlock unlimited` and `* hard memlock unlimited` in
`/etc/security/limits.conf`, checked with `ulimit -l` [NCCL troubleshooting
page][nccl-ts]. The page gives no container flags. Two man pages explain the
pieces. getrlimit(2) defines `RLIMIT_MEMLOCK` as the most bytes that may be
locked, and says that "no limits are placed on the amount of memory that a
privileged process may lock, and this limit instead governs the amount of
memory that an unprivileged process may lock" [getrlimit(2)][getrlimit].
capabilities(7) describes `CAP_IPC_LOCK` as the right to "Lock memory
(mlock(2), mlockall(2), mmap(2), shmctl(2))" [capabilities(7)][caps].

The lab measured what the capability does in a non-root container (step 13).
`CapBnd` is `0000000000004000`, one bit, which is `IPC_LOCK`. `CapEff` and
`CapPrm` are zero. "Max locked memory" is 8388608 bytes, which is 8 MiB on
this node. The capabilities(7) rule for `execve` explains the empty effective
set: a process with a nonzero UID that calls `execve` has its permitted and
effective sets cleared [capabilities(7)][caps]. So `add: [IPC_LOCK]` on a
non-root Pod puts the capability in the bounding set and nothing more. The lab
goes no further. It does not show whether a real RDMA job needs `IPC_LOCK` or
how much memlock it needs, and the sources above do not say either, so the
chapter does not claim it. What the lab does show is the price of the ask at
admission, below.

**`hostNetwork`.** A Pod with `hostNetwork: true` shares the node's network
namespace. This run found no source that states why RDMA jobs use it. The lab
shows what it changes: the Pod's address is the node's address, and the Pod
sees the node's own interfaces. Reasoned from that, a rank can then name a
node NIC in `NCCL_SOCKET_IFNAME` without a secondary network. The alternative
is a secondary network attached with Multus, which [12.12][c12] built for
gloo.

Not every fabric asks for all three. The EFA page is the one fabric whose
docs show no `IPC_LOCK` and no `hostNetwork`. Both the plugin's example Pod
and the Network Operator quick start add `IPC_LOCK`. The quick start's Pod is the shape to recognise, not to copy: its
namespace must be labelled privileged to admit it, as the next subsection
shows.

### The level each ask forces

The table puts the three asks against the three levels. It shows what the lab
measured. A cell marked "not run" was not tested.

| Ask | restricted | baseline | privileged |
|---|---|---|---|
| The resource only (step 11) | admitted | not run | not run |
| The resource with `IPC_LOCK` (steps 12 and 13) | refused | refused | admitted, with a warn line |
| `hostNetwork` (step 14) | refused | refused | admitted, `podIP` = `hostIP` |

The messages differ in their wording. Restricted calls `IPC_LOCK` an
"unrestricted capability" and baseline calls it a "non-default capability".
Both name it. The [Pod Security Standards][psa] list the capabilities that
Baseline allows, and `IPC_LOCK` is not among them. They also disallow
`hostNetwork` at Baseline. [05.02][s02] teaches the Restricted rules.

Pod Security admission can also exempt requests by username, RuntimeClass
name or namespace in its admission configuration, and an exempt request skips
enforce, audit and warn ([admission page][psadm]). The lab does not take that
route. A namespace label puts the exception where a reader can see it, and
the registry records it.

### The registry entry

Every namespace that runs below `restricted` is in the exceptions registry,
`security/namespace-exceptions.yaml` ([05.09][s09]). The lab adds two
entries. They are the template for any fabric namespace of your own. The
fragment has no `kind:` and is not applied.

```yaml
  - namespace: p12-22-base
    level: baseline
    reason: >-
      The 12.22 lab shows what baseline refuses and what it admits for a Pod
      that asks for an RDMA extended resource, adds IPC_LOCK or uses
      hostNetwork. Baseline allows none of the last two, so the Pods the lab
      applies there are refused and no workload runs in it. Audit and warn stay
      at restricted. The lab runs on a kind cluster it is given and deletes the
      namespace at the end.
    upstream: https://kubernetes.io/docs/concepts/security/pod-security-standards/
    chapter: 12-kubernetes-for-machine-learning/22-collectives-parallelism-and-the-gpu-fabric.md
    expires: 2027-11-30

  - namespace: p12-22-fabric
    level: privileged
    reason: >-
      The 12.22 lab admits one Pod that adds the IPC_LOCK capability, which the
      Network Operator's own RDMA quick start adds to a Pod that asks for
      rdma/rdma_shared_device_a, and one Pod that uses hostNetwork. Baseline
      forbids both, so only privileged admits them. Each Pod keeps the rest of
      the baseline (non-root, no privilege escalation, all other capabilities
      dropped, read-only root filesystem). The namespace holds only those two
      Pods, audit and warn stay at restricted, and the lab deletes it at the
      end. The lab runs on a kind cluster it is given.
    upstream: https://docs.nvidia.com/networking/display/kubernetes26100/quick-start/macvlan-rdma-shared.html
    chapter: 12-kubernetes-for-machine-learning/22-collectives-parallelism-and-the-gpu-fabric.md
    expires: 2027-11-30
```

An entry needs a reason, the chapter that explains it, an upstream source and
an expiry no more than 12 months ahead. The registry gate checks both ways: a
`baseline` or `privileged` label with no entry fails, and so does an entry
that no label uses. After the expiry date the entry stops counting and the
gate fails until someone renews it or labels the namespace `restricted`.

Both namespaces keep audit and warn at `restricted`. That is why step 13 prints
a warning for a Pod that was admitted. The warning is the review's record of
what the namespace lets through, and it costs nothing to keep.

## NCCL variables that matter

NCCL reads these environment variables when it starts, and a wrong value is
hard to see from the Pod spec alone. The reference is the NCCL user guide's
[environment page][nccl-env]. That page is for NCCL 2.32.3, and the latest
NCCL release on GitHub is v2.32.7-1 ([releases][nccl-rel]), so check the
release notes before you rely on a default.

| Variable | What it does, per the page | Default |
|---|---|---|
| `NCCL_DEBUG` | Log level: VERSION, WARN, ATTN (2.32 and later), INFO, TRACE. | Not stated |
| `NCCL_SOCKET_IFNAME` | Prefixes that filter the interfaces NCCL uses. Loopback and docker interfaces are skipped unless no other exists. | Not stated |
| `NCCL_IB_HCA` | Filters the IB Verbs devices NCCL uses. At most 32 HCAs. | Not stated |
| `NCCL_NET_GDR_LEVEL` | Controls when GPUDirect RDMA is used between a NIC and a GPU, by path level: LOC, PIX, PXB, PHB or SYS. Renamed from `NCCL_IB_GDR_LEVEL` in 2.4.0. | Unset: NCCL selects by architecture |
| `NCCL_TOPO_DUMP_FILE` | A path. NCCL writes the XML topology there after detection, and overwrites the file. Since 2.6. | Not stated |
| `NCCL_ALGO` | Which algorithms NCCL may use: Ring, Tree, NVLS and others. A leading `^` excludes the listed ones. | Unset: NCCL chooses |
| `NCCL_IB_DISABLE` | Set to 1 to prevent the IB and RoCE transport. | Not stated |
| `NCCL_P2P_LEVEL` | The longest path over which GPUs use peer-to-peer. Values: LOC, NVL, PIX, PXB, PHB, SYS. | Unset: NCCL selects by architecture |

Where the page states no default, the table says so rather than guessing one.
[12.12][c12] used `GLOO_SOCKET_IFNAME` to pick the gloo interface, and
`NCCL_SOCKET_IFNAME` does the same job for NCCL.

### Timeouts

NCCL has three timeouts that matter when a fabric fails, and PyTorch adds a
fourth. Keep them apart.

- **`NCCL_IB_TIMEOUT`.** The default is 20 since NCCL 2.23. The timeout is
  4.096 microseconds times 2 to the power of the value, so the default is
  about 4.3 s per try. The range is 0 to 31, and 0 or 32 and above mean
  infinite.
- **`NCCL_IB_RETRY_CNT`.** The default is 7, in a range of 0 to 7. The page
  says the total wait is roughly the timeout times the retry count, which is
  about 30 s at the defaults.
- **`NCCL_SOCKET_RETRY_CNT` and `NCCL_SOCKET_RETRY_SLEEP_MSEC`.** The defaults
  are 34 retries and 100 ms, both since 2.24. The page gives the total as
  (N+1) x N/2 times the sleep, where N is the retry count. That is
  35 x 34 / 2 x 100 ms = 59.5 s, the "approx. 60 seconds" the page names.
- **PyTorch's process-group timeout.** The `init_process_group` default is
  "10 minutes for NCCL and 30 minutes for other backends", and it is "the
  duration after which collectives will be aborted asynchronously and the
  process will crash" ([distributed docs][pt-dist], the 2.16 page; the lab
  image is torch 2.15.0, so the lab did not check this default).
  `TORCH_NCCL_BLOCKING_WAIT` makes the process block for that long.

The 4.3 s and 30 s figures in the first two bullets are arithmetic on the
page's formula, not measurements. The NCCL page documents no watchdog, so
the abort on a hung job is PyTorch's timeout unless one of NCCL's own gave up
first. The IB settings govern the
InfiniBand and RoCE transport, the socket settings govern socket connections,
and PyTorch's timeout governs the collective as a whole. When a job hangs at
a collective, read the NCCL log to see which layer gave up before you change a
value.

### Reading nvidia-smi topo -m

`nvidia-smi topo -m` prints a matrix of how each GPU reaches each other GPU
and each NIC. The legend is in the HPC Advisory Council's [note on PCI and GPU
topology][topo-legend]. The lab does not run the command. The sample row below
is from the NVIDIA DGX BasePOD [deployment guide][basepod], page updated
2025-11-19, for an eight-GPU node. It is cited, not run.

| Code | Meaning in the legend |
|---|---|
| X | The device itself. |
| SYS | Crosses PCIe and the SMP interconnect between NUMA nodes. |
| NODE | Crosses PCIe and the interconnect between PCIe host bridges within a NUMA node. |
| PHB | Crosses a PCIe host bridge, typically the CPU. |
| PXB | Crosses multiple PCIe bridges without crossing the host bridge. |
| PIX | Crosses at most a single PCIe bridge. |
| NV# | A bonded set of # NVLinks. |

The sample's row for GPU0 reads as follows.

| From GPU0 to | Code in the sample |
|---|---|
| GPU1 to GPU7 | NV18 |
| NIC0 | PXB |
| NIC1 to NIC5 | NODE |
| NIC6 to NIC9 | SYS |

The sample is a four-node `pexec` capture, and its matrix has 56 NIC columns,
not eight. The table quotes the first ten. In GPU0's row the later columns
repeat the groups: PXB for NIC10 to NIC17, then NODE, then SYS at the end.
Read the row for the GPU and the NIC that a rank uses. NV18 between GPUs
means the GPUs talk over NVLink. PXB to NIC0 means that NIC is a PCIe hop or
more away without the CPU in the path. NODE and SYS mean the NIC is further
away, so GPUDirect RDMA from that NIC crosses more of the host. That is why
`NCCL_NET_GDR_LEVEL` and the NIC choice in `NCCL_IB_HCA` matter. To see what
NCCL itself detected, set `NCCL_TOPO_DUMP_FILE` and read the XML it writes.
Check the matrix on your own node before you set any of them. The sample is a
DGX node, and yours may differ.

### RoCE prerequisites (reading)

This subsection is reading, not a lab.

**PFC and ECN.** The Cumulus Linux page on RDMA over Converged Ethernet says
that RoCE "relies on ECN and PFC to operate", and that "RoCEv2 requires flow
control for lossless Ethernet" ([Cumulus page][cumulus]). PFC pauses the
traffic class that RoCE uses so that frames are not dropped. ECN marks packets
when a queue grows, so senders slow down before it overflows. The page's
lossless example uses `pfc-priority 3` and congestion mode ECN. Your switch
configuration will differ. RoCEv2 normally wants both on the path between the
NICs. The same page has a "RoCE lossy (with ECN)" mode, so lossless PFC is not
the only way to run it.

**One large cluster ran without DCQCN.** The Llama 3 paper says its RoCE
cluster used 400 Gbps links and that the team "successfully run a 24K GPU
cluster without traditional congestion control methods such as ... DCQCN"
[Llama 3 paper][llama3]. It did so with deep-buffer spine switches and E-ECMP
load balancing across 16 flows per GPU pair, on a topology its scheduler was
written for. So the Cumulus page's setup is one choice and not the only one,
but the Llama 3 setup is not permission to skip congestion control on an
ordinary RoCE fabric. This chapter does not go beyond that section of the
paper.

**GID index.** A common RoCE fault is the wrong Global ID index on the RoCE v2
NIC, and NCCL prints "NCCL WARN Call to ibv_modify_qp failed with error
Invalid argument" when it happens. The NCCL page says that "With NCCL 2.21 and
later releases, this environment variable should not be set" [NCCL
troubleshooting page][nccl-ts]. Before 2.21, run `show_gids` and set
`NCCL_IB_GID_INDEX` to the index of the RoCE v2 entry. From 2.21 on, leave it
unset.

**Interfaces.** An interface that is UP but cannot reach the other nodes can
make NCCL fail during initialisation or hang, and `NCCL_SOCKET_IFNAME` picks
the interface [NCCL troubleshooting page][nccl-ts]. That is a separate
decision from the RDMA device in `NCCL_IB_HCA`. Check each against the node's
own addresses.

**Policy on the secondary network.** An RDMA NIC attached through Multus is a
secondary network, and a NetworkPolicy does not cover it. [12.12][c12] shows
that in step 29. Plan the policy for the RDMA network as a separate object
([multi-networkpolicy][mnp]), and test it.

## Hands-on: the arithmetic, a sweep and a Pod that asks for a fabric

**Run it with its script.** The blocks below show what
[labs/12-22.sh](../examples/security-lab/labs/12-22.sh) runs, so do not paste
them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/12-22.sh`.

The lab has three parts. Part A checks the arithmetic of this chapter against
published figures, with no cluster. Part B runs an all-reduce sweep on a kind
cluster, first at two ranks and then at four, and fits a latency term and a
bandwidth term to the points. Part C advertises a fake RDMA resource on the
node and shows how the Pod Security levels treat a Pod that asks for it.

Read the numbers in Part B as measurements of this lab's setup. The ranks use
gloo on CPU over the Pod network, on one node with 4 vCPUs. They say nothing
about a GPU fabric. The resource in Part C is a number the lab writes onto the
node. No NIC is involved.

The script is [labs/12-22.sh][lab-script] and its recording is
[evidence/12-22.txt][lab-evidence]. Every output block below is checked
against the recording, and a line that reads `# ...` marks lines left out.
Run the script with `bash`, from a shell whose kubectl context is a kind
cluster you own: it refuses any other context and any remote Docker engine.
Steps 12 and 14 are deliberate refusals, and each is labelled as one.

A recorded exception applies, as in 06.06 and [12.20][c20]: the Dockerfile,
`sweep.py`, `rank.sh` and `fabric_calc.py` stay in the script, and so do the
two ServiceAccounts and default-deny policies of the base and fabric
namespaces, which match the ranks namespace's. Every other manifest the lab
applies is shown here in full, as the script generated it.

### Lab header

**Lab tier:** A (kind). Part A needs no cluster. **Recording:** a runner
recording, not the lab host: [run 50838561596][run-url], the second full run.

- kind v0.33.0 with its default node image, Kubernetes v1.37.0, kubectl
  v1.37.2, containerd 2.3.4 on the node. kind and kubectl are checked against
  the project's published SHA-256, and a mismatch removes the file and stops
  the script before the tool is used (step 1).
- Torch 2.15.0+cpu with gloo, from the hash-pinned requirements of
  [12.12][c12]. The base images are reused from [12.20][c20]'s lab:
  `python:3.12-slim` by digest
  `sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016`,
  and `busybox` 1.36 by digest
  `sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662`.
- The calculators are standard-library Python. The recording ran Python
  3.14.4.
- Host: a GitHub Actions runner with 4 vCPU, about 16 GiB of memory, Ubuntu
  26.04.1 LTS, Docker 29.4.2 and kernel 7.0.0-1024-azure. The script took
  about 2 minutes and the job about 3. Cost: nothing, and no cloud account.
- Isolation: three namespaces, `p12-22-ranks` (restricted), `p12-22-base`
  (enforce baseline) and `p12-22-fabric` (enforce privileged), the last two
  with a registry entry that expires 2027-11-30. Audit and warn are
  `restricted` in all three. The script deletes them, the node patch and the
  image when it exits. It removes the image from the first kind node only, and
  its guard against leftover namespaces refuses only when all three exist.
- The first recording, [run 50837629255][run-1-url], passed every check as
  well. Where the two differ, the text says so.

### Part A: the calculators and their tests

`fabric_calc.py` and `test_fabric_calc.py` are written by the script, and the
section on collectives shows how to extract them. The `Model` tests check the
fit and the ring simulation. The `Published` tests check the formulas against
figures from the papers and project docs that this chapter cites:
`test_nccl_tests_factors` against the [nccl-tests performance
notes][nccl-perf], `test_zero_table_1_7_5b` against [ZeRO's Table 1][zero],
and `test_llama3_table_4_mfu` against [Llama 3's Table 4][llama3], with a
one-point allowance because the paper's TFLOPs column looks rounded.

Step 1 pins the two tools. The script checks each binary against the SHA-256
of the published file before it runs anything.

<!-- gate: output -->
```text
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
```

The version checks follow.

```bash
kind version; kubectl version --client | head -1; python3 --version
```

<!-- gate: output -->
```text
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
Python 3.14.4
```

Steps 2 and 3 are not repeated here. Step 2 ran the 13 tests and the factor
command, and their output is in the section on collectives. Step 3 ran seven
worked examples, and each is shown where its arithmetic is explained: `coll`
(two runs), `wire` and `step` in the section on collectives, `bubble` in the
section on parallelism, and `mem` and `train` in the section on sizing. These
are arithmetic, not measurements.

### Part B: the sweep at two ranks and at four

Part B runs the sweep in Pods on the kind cluster `bookstore`. Step 4 checks
that the cluster is already there and reports the node's size.

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion,CPU:.status.capacity.cpu,MEMORY:.status.capacity.memory
nproc
```

`nproc` and, in step 8, `/proc/loadavg` exist only on Linux. The lab ran on a
Linux runner. On macOS those lines print an error and the CPU figures read as
empty, and the rest of the run is unaffected.

<!-- gate: output -->
```text
NAME                      VERSION   CPU   MEMORY
bookstore-control-plane   v1.37.0   4     16366600Ki
4
```

Step 5 builds the torch CPU image from 12.12's recipe and loads it into the
cluster. The grep keeps only the torch version line and any error.

```bash
docker build --progress=plain -t "$GLOO" gloo 2>&1 | grep -E 'torch 2\.|ERROR' | sed 's/^#[0-9]* [0-9.]* //'
kind load docker-image "$GLOO" --name "$CL" 2>&1 | tail -n 1
```

<!-- gate: output -->
```text
torch 2.15.0+cpu gloo True
Image: "p12-22/gloo:dev" with ID "sha256:eacacd5107b7ce7ce6d7a5149c214706e12dca3792a001f6b7e407f138fe6413" not yet present on node "bookstore-control-plane", loading...
```

Step 6 creates the three namespaces. They differ in their enforce label. The
ranks namespace is `restricted`, the base namespace is `baseline` and the
fabric namespace is `privileged`. Part C uses the last two. The labels are the
ones in the registry entries above. If you build the manifests from this
chapter and not from the script, create the same ServiceAccount `lab`
(`automountServiceAccountToken: false`) in `p12-22-base` and `p12-22-fabric`
before step 12, or run the script. The Pods set `serviceAccountName: lab`, and
without it they fail on a missing ServiceAccount before Pod Security is reached.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p12-22-ranks
  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}
---
apiVersion: v1
kind: Namespace
metadata:
  name: p12-22-base
  labels: {pod-security.kubernetes.io/enforce: baseline, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}
---
apiVersion: v1
kind: Namespace
metadata:
  name: p12-22-fabric
  labels: {pod-security.kubernetes.io/enforce: privileged, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}
```

The ranks namespace also gets a ServiceAccount without a mounted token, a
default-deny policy, a headless Service that gives rank 0 a stable name, and a
policy that lets the ranks talk to each other and to DNS.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: lab, namespace: p12-22-ranks}
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-22-ranks}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: v1
kind: Service
metadata: {name: ranks, namespace: p12-22-ranks}
spec:
  clusterIP: None
  publishNotReadyAddresses: true
  selector: {app: ranks}
  ports: [{name: rendezvous, port: 29500}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-ranks, namespace: p12-22-ranks}
spec:
  podSelector: {matchLabels: {app: ranks}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {app: ranks}}}]
  egress:
    - to: [{podSelector: {matchLabels: {app: ranks}}}]
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
```

```bash
kubectl apply -f ns.yaml 2>&1 | grep -c created
kubectl get ns "$NSR" "$NSB" "$NSF" -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```text
11
NAME            STATUS   AGE   ENFORCE
p12-22-ranks    Active   0s    restricted
p12-22-base     Active   0s    baseline
p12-22-fabric   Active   0s    privileged
```

The sweep is an Indexed Job with two Pods, so each Pod is one `torchrun`
launcher and one node of the rendezvous. This is the four-rank Job: two
processes per Pod, and a memory limit of 1152Mi that step 7 explains. The
two-rank Job is the same with `PROCS` 1, name and `MASTER` `ranks-2`, and a
limit of 1024Mi. The Pod carries the baseline in full, and the image is the
one built in step 5.

```yaml
apiVersion: batch/v1
kind: Job
metadata: {name: ranks-4, namespace: p12-22-ranks}
spec:
  completionMode: Indexed
  completions: 2
  parallelism: 2
  backoffLimit: 0
  template:
    metadata:
      labels: {app: ranks}
    spec:
      subdomain: ranks
      restartPolicy: Never
      serviceAccountName: lab
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, fsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: ranks
          image: p12-22/gloo:dev
          imagePullPolicy: Never
          command: ["sh", "/app/rank.sh"]
          env:
            - {name: HOME, value: /tmp}
            - {name: TMPDIR, value: /tmp}
            - {name: PYTHONDONTWRITEBYTECODE, value: "1"}
            - {name: PROCS, value: "2"}
            - {name: MASTER, value: "ranks-4-0.ranks"}
            - {name: GLOO_SOCKET_IFNAME, value: eth0}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 500m, memory: 256Mi}, limits: {memory: 1152Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
```

Step 7 is the two-rank run. The `check:` line after the table is the script's
own test that the Job completed. The second block shows how the four-rank
limit was set: from the measured one-process Pod peak.

```bash
kubectl -n "$NSR" logs -l job-name=ranks-2 --tail=-1 --prefix=false | grep -E '^(size|ranks )'
kubectl -n "$NSR" logs -l job-name=ranks-2 --tail=-1 --prefix=false | grep -E '^rank ' | sort
```

<!-- gate: output -->
```text
size    1 KiB  time     0.521 ms  algbw   0.0020 GB/s  busbw   0.0020 GB/s
size   16 KiB  time     0.591 ms  algbw   0.0277 GB/s  busbw   0.0277 GB/s
size  256 KiB  time     1.183 ms  algbw   0.2216 GB/s  busbw   0.2216 GB/s
size    4 MiB  time     2.745 ms  algbw   1.5282 GB/s  busbw   1.5282 GB/s
size   16 MiB  time     9.368 ms  algbw   1.7908 GB/s  busbw   1.7908 GB/s
size   64 MiB  time    36.483 ms  algbw   1.8395 GB/s  busbw   1.8395 GB/s
ranks 2, allreduce factor 1.00, sums correct: True
rank 0 peak RSS 307 MiB, Pod cgroup peak 376 MiB
rank 1 peak RSS 306 MiB, Pod cgroup peak 376 MiB
```

<!-- gate: output -->
```text
check: the two-rank Job completed: ok
measured Pod peak with one process: 376 MiB; the four-rank Pods get a limit of 1152 MiB (2 x peak x 1.5, rounded up to 64 MiB)
```

With the factor at 1.00, the two `busbw` columns match the `algbw` columns on
every row. At 64 MiB the run moved the data at 1.8395 GB/s. Each rank peaked
at 307 MiB resident, which matches the 300 MiB or so that 12.12 measured.

Step 8 is the four-rank run: two Pods, each with `torchrun
--nproc-per-node=2`, so four processes in all. The factor is 1.50 and the
sums are still correct.

```bash
kubectl -n "$NSR" logs -l job-name=ranks-4 --tail=-1 --prefix=false | grep -E '^(size|ranks )'
kubectl -n "$NSR" logs -l job-name=ranks-4 --tail=-1 --prefix=false | grep -E '^rank ' | sort
kubectl -n "$NSR" get pods -l job-name=ranks-4 -o custom-columns=NAME:.metadata.name,LIMIT:.spec.containers[0].resources.limits.memory,RESTARTS:.status.containerStatuses[0].restartCount,REASON:.status.containerStatuses[0].state.terminated.reason
```

<!-- gate: output -->
```text
size    1 KiB  time     2.609 ms  algbw   0.0004 GB/s  busbw   0.0006 GB/s
size   16 KiB  time     2.321 ms  algbw   0.0071 GB/s  busbw   0.0106 GB/s
size  256 KiB  time     2.366 ms  algbw   0.1108 GB/s  busbw   0.1662 GB/s
size    4 MiB  time     7.333 ms  algbw   0.5720 GB/s  busbw   0.8580 GB/s
size   16 MiB  time    21.019 ms  algbw   0.7982 GB/s  busbw   1.1973 GB/s
size   64 MiB  time    84.248 ms  algbw   0.7966 GB/s  busbw   1.1948 GB/s
ranks 4, allreduce factor 1.50, sums correct: True
rank 0 peak RSS 308 MiB, Pod cgroup peak 603 MiB
rank 1 peak RSS 307 MiB, Pod cgroup peak 603 MiB
rank 2 peak RSS 307 MiB, Pod cgroup peak 606 MiB
rank 3 peak RSS 308 MiB, Pod cgroup peak 606 MiB
NAME              LIMIT    RESTARTS   REASON
ranks-4-0-rmmxt   1152Mi   0          Completed
ranks-4-1-9dj75   1152Mi   0          Completed
```

<!-- gate: output -->
```text
check: the four-rank Job completed: ok
the machine has 4 CPUs for the node, the control plane and four ranks; the load average right after the run:
3.32 1.92 0.81 8/575 14538
```

Read the four-rank table against the two-rank one, and do not read the factor
as a speed-up. The four-rank run took longer at every size. At 64 MiB it took
84.248 ms where two ranks took 36.483 ms. Its `busbw` of 1.1948 GB/s is lower
than the two-rank 1.8395 GB/s. The factor of 1.5 raises the printed number by
50 percent, and the time did not fall to match.

Four ranks share 4 vCPUs with the node's own processes, and all the Pods sit
on one node's bridge. So these figures measure CPU and bridge contention on
this machine. The load average right after the run was 3.32 over one minute,
and the sampled node container peaked at 336 percent of 400 percent CPU (the
footprint, below). A normalised bus number cannot repair a CPU limit. The factor
says nothing about CPU contention, so what was measured is what to report.

Step 9 fits two terms to the six points of each sweep, a latency term and a
bandwidth term. It is a description of those six points, not a model checked
against other runs, and not a measurement of NCCL.

```bash
echo "ranks-2:"; python3 fabric_calc.py fit --n 2 <ranks-2.pts
echo "ranks-4:"; python3 fabric_calc.py fit --n 4 <ranks-4.pts
```

<!-- gate: output -->
```text
ranks-2:
  fit over 6 sizes at n=2: latency term 626 us, link bandwidth term 1.875 GB/s
# ...
ranks-4:
  fit over 6 sizes at n=4: latency term 2015 us, link bandwidth term 1.229 GB/s
```

The latency term rises about 3.2 times, from 626 us to 2015 us. The hop count
mostly explains that: a ring all-reduce takes 2(n-1) hops, which is 2 at two
ranks and 6 at four, a factor of 3, and 626 x 3 = 1878 us. The fall in the
bandwidth term, from 1.875 GB/s to 1.229 GB/s, is where the CPU and bridge
contention above shows. The fit does not separate a fabric effect from a host
effect.

The two recordings differ. The first gave 2.048 GB/s at two ranks and, at
four, algbw 0.908 and busbw 1.361 GB/s at 64 MiB. The second, shown here, gave
1.8395 GB/s and 1.1948 GB/s. That is about 10 to 12 percent from one run to
the next (10.2 percent at two ranks, 12.2 percent at four), so one run is not
a benchmark. Treat the two recordings as two samples.

### Part C: a fake RDMA resource and the Pod Security level

Part C advertises eight units of `rdma/rdma_shared_device_a` with a status
patch, as the section on the Pod side of RDMA describes. The scheduler then
treats the node as if it had them. The steps show what admission does with a
Pod that asks for the resource, and with a Pod that also asks for a
capability or the host network.

Step 10 patches the node. The patch sets both capacity and allocatable, so
the scheduler sees eight units. The `~1` in each path is the escaped slash of
`rdma/rdma_shared_device_a`.

```bash
kubectl patch node "$NODE" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/rdma~1rdma_shared_device_a","value":"8"},{"op":"add","path":"/status/allocatable/rdma~1rdma_shared_device_a","value":"8"}]' >/dev/null
kubectl get node "$NODE" -o jsonpath='capacity {.status.capacity.rdma/rdma_shared_device_a}, allocatable {.status.allocatable.rdma/rdma_shared_device_a}{"\n"}'
```

<!-- gate: output -->
```text
capacity 8, allocatable 8
```

Step 11 applies a Pod that asks only for the resource, in the `restricted`
namespace. Save it as `hca-only.yaml`. The Pod is the baseline with one
addition, the resource under `limits`. The script builds every Pod of Part C
from one shell function, and the manifests below are what it generated.

```yaml
apiVersion: v1
kind: Pod
metadata: {name: hca-only, namespace: p12-22-ranks}
spec:
  hostNetwork: false
  serviceAccountName: lab
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
      command: ["sh", "-c", "sleep 600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi, rdma/rdma_shared_device_a: 1}}
```

```bash
kubectl apply -f hca-only.yaml
kubectl -n "$NSR" wait --for=condition=Ready pod/hca-only --timeout=90s
kubectl describe node "$NODE" | grep -E '^ +rdma/rdma_shared_device_a'
```

<!-- gate: output -->
```text
pod/hca-only created
pod/hca-only condition met
  rdma/rdma_shared_device_a:  8
  rdma/rdma_shared_device_a:  8
  rdma/rdma_shared_device_a  1           1
```

<!-- gate: output -->
```text
check: the resource-only Pod runs in the restricted namespace: ok
```

The first two `rdma` lines are the node's capacity and allocatable. The last
is the Pod's request and limit, each 1, in the node's allocated resources. A
resource name alone is not a privilege: the Pod asks for no capability, and
`restricted` admits it. This is not a test that a device works.

Step 12 is a **deliberate refusal**. The same Pod adds `IPC_LOCK` and is
applied to the `restricted` namespace and to the `baseline` namespace. The two
manifests are `hca-ipc-restricted.yaml` and `hca-ipc-base.yaml`. They differ
from step 11's only in `metadata.namespace`, the name `hca-ipc` and this
fragment, which has no `kind:` and is not applied by itself:

```yaml
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"], add: ["IPC_LOCK"]}}
```

```bash
kubectl apply -f hca-ipc-restricted.yaml
kubectl apply -f hca-ipc-base.yaml
```

<!-- gate: output -->
```text
Error from server (Forbidden): error when creating "hca-ipc-restricted.yaml": pods "hca-ipc" is forbidden: violates PodSecurity "restricted:latest": unrestricted capabilities (container "app" must not include "IPC_LOCK" in securityContext.capabilities.add)
Error from server (Forbidden): error when creating "hca-ipc-base.yaml": pods "hca-ipc" is forbidden: violates PodSecurity "baseline:latest": non-default capabilities (container "app" must not include "IPC_LOCK" in securityContext.capabilities.add)
```

<!-- gate: output -->
```text
check: IPC_LOCK is refused at restricted: ok
check: IPC_LOCK is refused at baseline: ok
```

Step 13 applies the same Pod to the `privileged` namespace, where it is
admitted, and reads its capabilities from inside the container. The warn line
is the namespace's `restricted` warn label saying what the Pod would break.
Save the manifest as `hca-ipc-fabric.yaml`. `drop: ["ALL"]` stays, and
`IPC_LOCK` is added back by name. Any other capability a Pod needs is listed
the same way, and then the level has to allow it.

```yaml
apiVersion: v1
kind: Pod
metadata: {name: hca-ipc, namespace: p12-22-fabric}
spec:
  hostNetwork: false
  serviceAccountName: lab
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
      command: ["sh", "-c", "sleep 600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"], add: ["IPC_LOCK"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi, rdma/rdma_shared_device_a: 1}}
```

```bash
kubectl apply -f hca-ipc-fabric.yaml
kubectl -n "$NSF" wait --for=condition=Ready pod/hca-ipc --timeout=90s
kubectl -n "$NSF" exec hca-ipc -- sh -c 'grep -E "^(CapBnd|CapEff|CapPrm)" /proc/self/status; grep -i "max locked memory" /proc/self/limits'
```

<!-- gate: output -->
```text
Warning: would violate PodSecurity "restricted:latest": unrestricted capabilities (container "app" must not include "IPC_LOCK" in securityContext.capabilities.add)
pod/hca-ipc created
pod/hca-ipc condition met
CapPrm: 0000000000000000
CapEff: 0000000000000000
CapBnd: 0000000000004000
Max locked memory         8388608              8388608              bytes     
```

<!-- gate: output -->
```text
check: the IPC_LOCK Pod runs in the privileged namespace: ok
check: IPC_LOCK (bit 14) is in the bounding set and nothing else is: ok
```

`CapBnd` holds `0000000000004000`, which is bit 14, `CAP_IPC_LOCK` in
[capabilities(7)][caps], and nothing else. The effective set is empty because
the Pod runs as a non-root user and `execve` clears the sets, as the section
on the Pod side of RDMA explains. `Max locked memory` is the `RLIMIT_MEMLOCK`
limit, 8388608 bytes, which is 8 MiB. The audit label would record the same
decision in the API server's audit log. This lab does not print that log, so
the warn line is the only trace here.

Step 14 is the second **deliberate refusal**. A Pod with `hostNetwork: true`
shares the node's network namespace. The manifests are `hostnet-base.yaml`,
`hostnet-restricted.yaml` and `hostnet-fabric.yaml`. The refused two differ
from the admitted one only in `metadata.namespace` and this fragment, which
has no `kind:` and is not applied by itself:

```yaml
spec:
  hostNetwork: true
```

The admitted Pod, in the `privileged` namespace, is below. It adds no
capability and asks for no resource.

```yaml
apiVersion: v1
kind: Pod
metadata: {name: hostnet, namespace: p12-22-fabric}
spec:
  hostNetwork: true
  serviceAccountName: lab
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
      command: ["sh", "-c", "sleep 600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
```

```bash
kubectl apply -f hostnet-base.yaml
kubectl apply -f hostnet-restricted.yaml
kubectl apply -f hostnet-fabric.yaml
kubectl -n "$NSF" wait --for=condition=Ready pod/hostnet --timeout=90s
kubectl -n "$NSF" get pod hostnet -o jsonpath='podIP {.status.podIP}, hostIP {.status.hostIP}{"\n"}'
kubectl -n "$NSF" exec hostnet -- sh -c 'hostname; ip -o -4 addr show | cut -d" " -f2,7'
```

<!-- gate: output -->
```text
Error from server (Forbidden): error when creating "hostnet-base.yaml": pods "hostnet" is forbidden: violates PodSecurity "baseline:latest": host namespaces (hostNetwork=true)
Error from server (Forbidden): error when creating "hostnet-restricted.yaml": pods "hostnet" is forbidden: violates PodSecurity "restricted:latest": host namespaces (hostNetwork=true)
Warning: would violate PodSecurity "restricted:latest": host namespaces (hostNetwork=true)
pod/hostnet created
pod/hostnet condition met
podIP 172.18.0.2, hostIP 172.18.0.2
bookstore-control-plane
lo 127.0.0.1/8
eth0 172.18.0.2/16
vethb9f9ea50 10.244.0.1/32
vethbf224c99 10.244.0.1/32
veth21ffb7ac 10.244.0.1/32
vethd5aa2e5f 10.244.0.1/32
veth25dedaa7 10.244.0.1/32
```

<!-- gate: output -->
```text
check: hostNetwork is refused at baseline: ok
check: a hostNetwork Pod shares the node address: ok
```

The `podIP` and `hostIP` are the same address, and the Pod's hostname and
interface list are the node's, veth interfaces included. That is what a
`hostNetwork` Pod is. It matters for policy. The
[NetworkPolicy documentation][netpol] says the behaviour for `hostNetwork`
Pods is undefined, and that the most common implementation ignores them when
it matches selectors and treats their traffic as traffic to or from the node.
This lab did not apply a policy to a `hostNetwork` Pod, so the chapter makes
no claim about one.

### The footprint

The lab ran on a runner with about 16 GiB, and these are the numbers the
script measured while it ran.

The Pod cgroup peak was 376 MiB with one process and 603 to 606 MiB with two
processes in the same Pod. The four-rank limit of 1152 MiB came from the
formula the script used, 2 x 376 MiB x 1.5, rounded up to the next 64 MiB. The
formula over-provisions: two processes peaked at about 605 MiB, well under
twice the one-process peak of 376 MiB, and the limit was nearly twice the
measured peak. A tighter limit from the measured 605 MiB is the honest
follow-up. [01.03][p03] covers requests and memory limits.

The node container peaked at 1.54 GiB in the first recording and at 1785.9 MiB,
which is 1.74 GiB, in the second, with CPU at 336 percent of 400 percent. The
script samples the node's memory with `docker stats` while the ranks run, and
reads the host's pressure file at the end.

```bash
python3 peak.py mem.samples "$(nproc)"
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE"
cat /proc/pressure/memory 2>/dev/null || echo "(no /proc/pressure/memory on this host)"
```

<!-- gate: output -->
```text
peak of the node container while the ranks ran: 1785.9 MiB (1.74 GiB), CPU 336% of 400% (4 CPUs)
bookstore-control-plane 655.2MiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=1989
full avg10=0.00 avg60=0.00 avg300=0.00 total=5
```

The second line is the node container after the run, at 655.2 MiB. The last
two are the host's memory pressure as the kernel reports it. The `total`
values are cumulative, and the lab does not interpret them further. What
was measured is this: the node container peaked at 1.74 GiB and was at
655 MiB afterwards, on a runner with about 16 GiB. The lab did not measure a
smaller machine.

### Cleanup

Step 16 removes the three namespaces, the node patch from step 10, the image
and the work directory. The script does this itself, on exit as well, so you
do not run it by hand. The last line of its output is the count of failed
checks.

<!-- gate: output -->
```text
checks failed: 0
```

### What did not work the first time

No step failed in either recording, and each had 0 failed checks.

- The second recording added a sample of the node's CPU, which gave the 336
  percent figure, and printed algbw to four decimal places. At three, the
  four-rank 1 KiB figure read 0.000. At four it reads 0.0004.
- The limit formula over-provisioned, as the footprint says.

### What the lab showed

- The 13 unit tests pass, so the calculators agree with the published figures
  they check, within the tolerances the tests set.
- At two ranks busbw equals algbw. At four ranks the factor is 1.50, and busbw
  is lower than at two ranks because four ranks and the node share 4 vCPUs.
  The two recordings differ by about 10 to 12 percent. The sweep measures a
  CPU Pod network on one node, not a fabric.
- A Pod that asks only for `rdma/rdma_shared_device_a` is admitted at
  `restricted`, and the scheduler counts it as one of the eight units.
- `IPC_LOCK` is refused at `restricted` and at `baseline`, and admitted at
  `privileged` with a warning. In the admitted Pod the bounding set holds
  `CAP_IPC_LOCK` and the effective set is empty.
- `hostNetwork` is refused at `baseline` and at `restricted`, and admitted at
  `privileged`, where the Pod's address is the node's address.

## Cited, not run

The lab ran gloo on CPU over the Pod network, the node's resource accounting
on a patched node, and several Pods with different capability and host-network
settings. Several things this chapter says go further than that. Each one
below names its source and the reason it was not run.

- **NCCL algorithm choice and real busbw.** Which algorithm NCCL picks (ring,
  tree, NVLS, CollNet) and the busbw a GPU fabric reaches on NVLink, NVSwitch
  or InfiniBand are in [nccl-tests PERFORMANCE.md][nccl-perf] and the
  [NCCL environment page][nccl-env]. Not run: the lab has no GPU and no
  fabric, so NCCL never ran.
- **RDMA plugins, the Network Operator, EFA and GPUDirect RDMA.** The
  [RDMA shared device plugin][rdma-plugin], the
  [SR-IOV device plugin][sriov-plugin], the
  [Network Operator quick start][netop-qs] and the [EFA page][efa]. Not run:
  the lab has no RDMA NIC and no EFA device. Its resource was a number
  patched onto a kind node.
- **`nvidia-smi topo -m` and `NCCL_TOPO_DUMP_FILE` on hardware.** The legend
  is in the [HPC Advisory Council note][topo-legend], the sample in the
  [DGX BasePOD guide][basepod], and the dump variable on the NCCL page. Not
  run: both need GPUs and NICs to show anything.
- **NCCL and PyTorch timeouts.** `NCCL_IB_TIMEOUT`, `NCCL_IB_RETRY_CNT`, the
  `NCCL_SOCKET_RETRY_*` pair and PyTorch's `init_process_group` timeout are on
  the NCCL page and in the [distributed docs][pt-dist]. Not run: no
  collective in the lab hung, so no timeout fired.
- **ZeRO, FSDP, tensor, pipeline, sequence and expert parallel runs, and real
  MFU.** The [ZeRO][zero], [Megatron-LM][megatron],
  [sequence parallelism][sp], [GShard][gshard], [PaLM][palm] and
  [Llama 3][llama3] papers, with Table 4 of the last for measured MFU, and
  the [FSDP2 `fully_shard` page][fsdp2] for `reshard_after_forward`. Not run:
  the lab ran a calculator, not a model, and it has no multi-node NVLink
  domain.
- **RoCE prerequisites and the memlock failure.** The [Cumulus RoCE
  page][cumulus] covers PFC and ECN, and the [NCCL troubleshooting
  page][nccl-ts] covers the GID index and the `ibv_reg_mr` memlock failure.
  Not run: there is no lossless fabric to configure, and the lab never
  reached `ibv_reg_mr`.
- **NetworkPolicy for `hostNetwork` Pods on this CNI.** The
  [NetworkPolicy page][netpol]. Not run: the lab showed only that `podIP`
  equals `hostIP`, not what a policy does to such a Pod. The Multus secondary
  network case is [12.12][c12]'s step 29.
- **Serving on N GPUs.** Tensor-parallel weights, KV heads, the decode
  ceiling, chunked prefill and preemption are [12.17][c17]'s, and this
  chapter does not cover them.

## How it works under the hood

### Why busbw uses 2(n-1)/n

The derivation is in the section on collectives: a ring all-reduce runs
2(n-1) steps, and each step moves S/n bytes out of every rank. The lab does
not take the algebra on trust. `test_ring_simulation_moves_the_factor` runs
the two phases on lists of numbers for n = 2, 3, 4 and 8, checks that every
rank ends with the right sum, and counts the elements each rank sent. The
count equals the factor times the buffer length every time, 1 x at n = 2 and
1.5 x at n = 4. The factor therefore describes bytes moved per rank, and it
does not measure the link. Compare busbw with the hardware peak, not with
algbw. The step 7 and 8 tables show the factor applied: at 64 MiB the
four-rank busbw is 1.5 times its algbw (1.1948 against 0.7966 GB/s).

### Why a non-root process gets CapEff 0 after `add: [IPC_LOCK]`

A capability in a container's bounding set is not a capability the process
holds. The bounding set limits what a process can gain through `execve`, and
it hands nothing over. The capabilities(7) rule is that a process with nonzero
UIDs that calls `execve` has its permitted and effective sets cleared
[capabilities(7)][caps], unless the file has capabilities or the process has
ambient ones. The Pod's process is non-root and has neither, so it starts with
`CapPrm` and `CapEff` at zero even though `CapBnd` holds `IPC_LOCK`. Step 13
shows exactly that. The memlock limit is a separate rule. getrlimit(2) says it
governs an unprivileged process [getrlimit(2)][getrlimit], and the lab's limit
was 8 MiB. A process that must pin more than that depends on the limit being
raised, whatever the capability set says, which is the fix the NCCL page gives
for `ibv_reg_mr` [NCCL troubleshooting page][nccl-ts]. A Pod cannot set that
limit itself, so the raise happens in the container runtime on the node.

### An extended resource is a count the scheduler subtracts

A device plugin, or a status patch as in this lab, puts an integer under a
resource name on the node. The API server does not interpret it, and the
scheduler subtracts each Pod's request from the node's allocatable amount.
Kubernetes "does not need to know what a dongle is" [extended resource
task][ext-res]. The lab advertised eight and admitted a Pod that asked for
one, and the `describe` output in step 11 shows the request counted against
the node: 8 capacity, 8 allocatable, 1 requested and 1 limited.

Admission looks only at the Pod's security fields. The scheduler looks only
at the count. Neither checks that an RDMA device exists on the host. That is
the job of the device plugin and its configuration, which is why the shared
plugin's config names real interfaces (`ifNames`).

### What the launcher did without a rendezvous service

Each Pod of the Job ran one `torchrun` launcher with `--nnodes=2`, its own
`--node-rank` from the Job's completion index, and a fixed master address.
Nothing had to be discovered, so [12.04][c04]'s account of rendezvous is not
repeated. The master address was `ranks-4-0.ranks`: the name of Pod 0 of an
Indexed Job whose Pods set `subdomain: ranks`, under the headless Service
`ranks`. A headless Service has no cluster IP, and each Pod gets a DNS record
of its own, so the ranks reach rank 0 directly. `publishNotReadyAddresses`
makes the name resolve before Pod 0 is ready, which matters because every
rank needs the name at start. The allow-ranks policy lets the ranks resolve it
through DNS in `kube-system` and reach each other, and nothing else.

## Production notes

> **In production:** Raise the memlock limit where the container runtime sets
> it, on the node. As of Kubernetes 1.37 the Pod API has no field for
> `RLIMIT_MEMLOCK` (I found none in the [Pod API reference][pod-api]), so a
> container gets the limit its runtime gives it, and the 8 MiB in step 13 is
> that value on the lab node. KEP-5758 proposes
> `spec.containers[].securityContext.ulimits` (alpha, targeted for v1.38, gate
> `ContainerUlimits`, `memlock` allowed), and the KEP says only the Privileged
> level may set it ([KEP-5758][kep5758]).
> The NCCL page sets the limit in the host's `limits.conf`, which governs a
> login session on the host, and checks it with `ulimit -l`. It gives no
> container flags, so read your runtime's documentation to change its default,
> and check the result with `ulimit -l` inside a test Pod.

> **In production:** Put the privileged level on a namespace that holds only
> the fabric Pods, and nothing else. Keep audit and warn at `restricted`, so
> every Pod there that breaks the restricted level still shows up in the API
> server's warnings and the audit log, and the review sees the list. Give the
> namespace a registry entry with a reason and an expiry.

> **In production:** Re-measure busbw per node class on the real fabric, with
> the same sizes and rank counts as the lab, and keep the result with the
> baseline from [12.20][c20]. A number from gloo on CPU shows that the harness
> works. It says nothing about the fabric.

> **In production:** Use `NCCL_DEBUG=INFO` to diagnose a failing job, and turn
> it off once the cause is known. It is verbose, and reasoned from the
> interface and HCA variables it names interfaces and addresses, so a log
> leaves the cluster only after the same redaction as any other.

> **In production:** Do not set `NCCL_IB_GID_INDEX` on NCCL 2.21 or later. The
> NCCL troubleshooting page says it should not be set from 2.21 on. Set it
> only on an older release, to the RoCE v2 index that `show_gids` reports, and
> check the page again when you move to a new NCCL release.

## Quick Reference

### Advertise a device count on a node

```bash
kubectl patch node "$NODE" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/rdma~1rdma_shared_device_a","value":"8"},{"op":"add","path":"/status/allocatable/rdma~1rdma_shared_device_a","value":"8"}]' >/dev/null
kubectl get node "$NODE" -o jsonpath='capacity {.status.capacity.rdma/rdma_shared_device_a}, allocatable {.status.allocatable.rdma/rdma_shared_device_a}{"\n"}'
kubectl describe node "$NODE" | grep -E '^ +rdma/rdma_shared_device_a'
```

### Pod Security labels for each namespace

| Namespace | enforce | audit | warn |
|---|---|---|---|
| Ordinary workloads | `restricted` | `restricted` | `restricted` |
| Fabric Pods with `IPC_LOCK` or `hostNetwork` | `privileged` | `restricted` | `restricted` |

The label keys are `pod-security.kubernetes.io/enforce`,
`pod-security.kubernetes.io/audit` and `pod-security.kubernetes.io/warn`, as
the [Pod Security Admission page][psadm] lists them. A namespace at
`privileged` needs a registry entry, as in the entries above.

### Work out the fabric arithmetic

```bash
python3 fabric_calc.py factor allreduce 4
python3 fabric_calc.py coll allreduce --n 64 --size 14e9 --link-gbs 50 --alpha-us 5
python3 fabric_calc.py wire --params 7e9 --dp 64 --nic-gbps 400
python3 fabric_calc.py step --params 7e9 --tokens-per-gpu 8192 --peak-tflops 989.5 --mfu 0.4 --dp 64 --nic-gbps 400
python3 fabric_calc.py mem --params 7.5e9 --dp 64
python3 fabric_calc.py train --params 405e9 --tokens 15.6e12 --gpus 16384 --peak-tflops 989.5 --mfu 0.4
python3 fabric_calc.py bubble --p 16 --m 64
```

### The fabric Pod, admitted only in the privileged namespace

This fragment has no `kind:` and shows the fields that matter. The complete
Pod is the one in step 13.

```yaml
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"], add: ["IPC_LOCK"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi, rdma/rdma_shared_device_a: 1}}
```

### Checklist before a fabric Pod goes in

- [ ] The namespace holds only fabric Pods, and its enforce label is
      `privileged`.
- [ ] Audit and warn on that namespace are `restricted`.
- [ ] `IPC_LOCK` is the only capability added, and `drop: ["ALL"]` stays.
- [ ] The Pod asks for the device resource under `limits`.
- [ ] The memlock limit is raised in the container runtime on the node, and
      `ulimit -l` inside a test Pod shows it.
- [ ] `automountServiceAccountToken` is `false`, and the Pod has its own
      ServiceAccount when it calls the API.
- [ ] The Pod does not use `hostNetwork` unless the registry entry says why.
- [ ] The exception has a registry entry with its reason, its chapter and an
      expiry date.

## Test your understanding

1. The lab reports busbw equal to algbw at two ranks. Why does the
   normalisation only show from three ranks on?

    <details><summary>Show answer</summary>

    At n = 2 the all-reduce factor is 2(2-1)/2 = 1, so busbw equals algbw and
    the columns in the two-rank output match. At n = 3 it is 2(3-1)/3 = 4/3, so
    the two differ, and the four-rank run gives 1.5.

    </details>

2. ZeRO stage 3 adds to the bytes each rank sends. By what factor does it grow
   over stage 0, and why?

    <details><summary>Show answer</summary>

    Stage 3 sends 41.34 GB per rank per step against 27.56 GB at stage 0, a
    ratio of 1.5. Stage 3 also shards the parameters, which adds one more
    parameter gather of Psi on top of the baseline's 2 Psi, so 3 Psi in all.

    </details>

3. A 7.5B-parameter model trains at DP 64 with ZeRO stage 2. How much memory
   does each GPU hold for model state, and what does that number leave out?

    <details><summary>Show answer</summary>

    The `mem` command gives 16.64 GB per GPU at stage 2 with DP 64. It leaves
    out activations, communication buffers and allocator fragmentation, so it
    is a floor.

    </details>

4. A 405B model is trained on 16,384 GPUs at 40% MFU with 3.79e25 FLOPs. How
   long does the run take on the lab's arithmetic, and which number in it is
   an input and not a measurement?

    <details><summary>Show answer</summary>

    3.79e25 FLOPs over 16,384 GPUs at 40% of 989.5 TFLOPs gives 5.85e6 seconds,
    which is 67.7 days. The 40% is an input you choose, and 989.5 is the H100
    SXM dense BF16 peak, half of the sparse figure on the data sheet. Neither
    is a measurement of a real run.

    </details>

5. Why does tensor parallelism stay inside one node, and what crosses the
   network instead?

    <details><summary>Show answer</summary>

    Tensor parallelism needs two all-reduces in the forward pass and two in the
    backward pass of every layer. NVLink inside an H100 SXM server is listed
    at 900 GB/s per GPU ([H100 page][h100]), which is a bidirectional total, so
    about 450 GB/s each way. The Llama 3 cluster's network is 400 Gbps, which is
    50 GB/s each way ([Llama 3 paper][llama3]). [12.17][c17] makes the same
    argument in "Why the first stays inside a node". Pipeline parallelism
    sends one activation tensor between stages per microbatch, which is far
    less traffic, so it is the one that crosses nodes.

    </details>

6. SECURITY: a Pod adds `IPC_LOCK`. Which Pod Security level must its
   namespace enforce? What does the registry entry for that exception hold,
   and why do audit and warn stay at `restricted`?

    <details><summary>Show answer</summary>

    Privileged. The lab shows the Pod refused at `baseline` and at `restricted`
    and admitted only in the privileged namespace. The registry entry holds the
    level, the reason, the upstream source, the chapter and an expiry within 12
    months. Audit and warn stay at `restricted` so the API server still warns,
    and the audit log still records, that the Pod would break the restricted
    rule, and the exception stays visible to a review.

    </details>

7. SECURITY: a `hostNetwork` Pod shares the node's network namespace. What
   does that change for a NetworkPolicy, and why does it matter on a shared
   node?

    <details><summary>Show answer</summary>

    A `hostNetwork` Pod has the node's address, and the NetworkPolicy page
    calls the behaviour for it undefined. The most common implementation
    ignores such Pods when it matches `podSelector` and `namespaceSelector` and
    treats their traffic as node traffic, so a default-deny policy in the
    namespace may not restrict them. The lab did not test a policy, so this is
    the cited behaviour. On a shared node the traffic then looks like the
    node's own. Refusing `hostNetwork` at admission is the control, and a
    policy cannot be relied on to contain it.

    </details>

8. The Pod is non-root and adds `IPC_LOCK`, but its effective set is empty.
   Why, and what does the memlock limit add to the picture?

    <details><summary>Show answer</summary>

    `execve` clears the permitted and effective sets of a non-root process
    unless the file has capabilities or the process has ambient ones. The
    bounding set only limits what can be gained, so `IPC_LOCK` sits in `CapBnd`
    and nothing reaches `CapEff`. The memlock limit is a separate rule that
    governs unprivileged processes. It was 8 MiB in the lab, and a registration
    larger than that is what raising it is for.

    </details>

### Answers

Each answer is in the fold-out under its question.

## Further reading

- [ZeRO: Memory Optimizations Toward Training Trillion Parameter Models][zero].
  The memory arithmetic and the communication volumes.
- Narayanan et al., [Efficient Large-Scale Language Model Training on GPU
  Clusters Using Megatron-LM][megatron]. The tensor and pipeline arithmetic
  and Takeaway 1.
- [PaLM: Scaling Language Modeling with Pathways][palm]. The definition of MFU
  and HFU.
- [The Llama 3 Herd of Models][llama3]. Table 4 gives the measured MFU at
  8,192 and 16,384 GPUs.
- [nccl-tests PERFORMANCE.md][nccl-perf]. The busbw factor for each
  collective.
- [NCCL environment variables][nccl-env]. Every variable named in this
  chapter, with its documented meaning.
- [capabilities(7)][caps]. The `execve` rule behind the empty effective set.
- Betsy Beyer, Chris Jones, Jennifer Petoff and Niall Murphy (eds.), Site
  Reliability Engineering: How Google Runs Production Systems, O'Reilly, 2016.
  Chapter 12, "Effective Troubleshooting", on forming a hypothesis and testing
  it against evidence, which is how to find the layer that gave up when a job
  hangs at a collective.

[c03]: 03-batch-and-gang-scheduling.md
[c04]: 04-distributed-training.md
[c11]: 11-dynamic-resource-allocation.md
[c12]: 12-gpu-fleet-operations.md
[c13]: 13-operating-an-inference-engine.md
[c15]: 15-inference-routing-and-multi-host-serving.md
[c16]: 16-sharing-a-gpu-fleet.md
[c17]: 17-serving-a-model-on-several-gpus.md
[c20]: 20-bringing-a-gpu-node-into-service.md
[c24]: 24-observing-training-and-gpu-efficiency.md
[s02]: ../05-security/02-pod-security.md
[s09]: ../05-security/09-running-security-on-a-platform-team.md
[p01]: ../01-core-workloads/01-pods.md
[p03]: ../01-core-workloads/03-resources-and-qos.md
[lab-script]: ../examples/security-lab/labs/12-22.sh
[lab-evidence]: ../examples/security-lab/evidence/12-22.txt
[run-url]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50838561596
[run-1-url]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50837629255
[nccl-perf]: https://raw.githubusercontent.com/NVIDIA/nccl-tests/master/doc/PERFORMANCE.md
[nccl-env]: https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html
[nccl-ts]: https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/troubleshooting/networking_troubleshooting.html
[nccl-blog]: https://developer.nvidia.com/blog/massively-scale-deep-learning-training-nccl-2-4
[nccl-rel]: https://github.com/NVIDIA/nccl/releases
[ddp]: https://docs.pytorch.org/docs/2.16/generated/torch.nn.parallel.DistributedDataParallel.html
[pt-dist]: https://docs.pytorch.org/docs/2.16/distributed.html
[fsdp]: https://raw.githubusercontent.com/pytorch/pytorch/v2.15.0/torch/distributed/fsdp/api.py
[zero]: https://arxiv.org/abs/1910.02054
[megatron]: https://arxiv.org/abs/2104.04473
[sp]: https://arxiv.org/abs/2205.05198
[gshard]: https://arxiv.org/abs/2006.16668
[kaplan]: https://arxiv.org/abs/2001.08361
[palm]: https://arxiv.org/abs/2204.02311
[llama3]: https://arxiv.org/abs/2407.21783
[h100]: https://www.nvidia.com/en-us/data-center/h100/
[fsdp2]: https://docs.pytorch.org/docs/2.15/distributed.fsdp.fully_shard.html
[kep5758]: https://www.kubernetes.dev/resources/keps/5758/
[rdma-plugin]: https://github.com/Mellanox/k8s-rdma-shared-dev-plugin
[rdma-example]: https://github.com/Mellanox/k8s-rdma-shared-dev-plugin/blob/master/example/test-hca-pod.yaml
[sriov-plugin]: https://github.com/k8snetworkplumbingwg/sriov-network-device-plugin
[netop-qs]: https://docs.nvidia.com/networking/display/kubernetes26100/quick-start/macvlan-rdma-shared.html
[netop-rn]: https://docs.nvidia.com/networking/display/kubernetes26100/release-notes.html
[efa]: https://docs.aws.amazon.com/eks/latest/userguide/node-efa.html
[ext-res]: https://kubernetes.io/docs/tasks/administer-cluster/extended-resource-node/
[pod-api]: https://kubernetes.io/docs/reference/kubernetes-api/workload-resources/pod-v1/
[psa]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[psadm]: https://kubernetes.io/docs/concepts/security/pod-security-admission/
[netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[mnp]: https://github.com/k8snetworkplumbingwg/multi-networkpolicy
[caps]: https://man7.org/linux/man-pages/man7/capabilities.7.html
[getrlimit]: https://man7.org/linux/man-pages/man2/getrlimit.2.html
[topo-legend]: https://hpcadvisorycouncil.atlassian.net/wiki/spaces/HPCWORKS/pages/1675034639/PCI+Switch+CPU+and+GPU+Direct+server+topology
[basepod]: https://docs.nvidia.com/dgx-basepod/deployment-guide-dgx-basepod/latest/nvlink.html
[cumulus]: https://docs.nvidia.com/networking-ethernet-software/cumulus-linux/Layer-1-and-Switch-Ports/Quality-of-Service/RDMA-over-Converged-Ethernet-RoCE
