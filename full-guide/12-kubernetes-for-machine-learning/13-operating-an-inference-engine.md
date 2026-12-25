# 13: Operating an inference engine: vLLM, its metrics and load tests

> Run vLLM as a service. Read what its slots and cache blocks do under load,
> which `/metrics` series show a queue building, and load test the engine
> without the test becoming the outage or the benchmark lying to you.

**Estimated time:** about 50 min read · about 30 min hands-on (the lab host
takes about 12 min, kind included, and the runner about 10 min)

**Prerequisites:** [12.06][ch06]: serving, and the one bullet on continuous
batching · [12.09][ch09]: vLLM under `restricted`, and its open `/metrics` ·
[06.06][ch0606]: closed and open load models, and Little's law ·
[06.07][ch0607]: burn rates · [01.01][ch0101]: the baseline every Pod here
carries · [05.02][ch0502]: the `restricted` level · [02.06][ch0206]:
default-deny

**You'll know after this:**

- say what prefill and decode each cost, and why time to first token includes
  queue time
- explain what `max-num-seqs` limits, and why requests queue while the cache
  is still far from full
- size the weights and the KV cache of a named model by formula, and say why
  the cache bounds the batch
- read `vllm:kv_cache_usage_perc` and `vllm:num_requests_waiting`, and say
  which limit each one reports
- bound prompt size with `max-model-len` and a gateway body cap
- run a closed concurrency sweep as a Job with a deadline, able to reach only
  the engines, find the knee, and check the numbers with Little's law
- fail a CI gate on a slower engine, and read the exit code
- wire a time-to-first-token burn-rate alert with 06.07's method

<!-- tags: llm-serving, vllm, inference, kv-cache, observability, load-testing, security, networkpolicy, prometheus, k6 -->

## Why this exists

The guide covers serving in [12.06][ch06] and securing it in [12.09][ch09].
The gap is between the two. 12.06 gives continuous batching one bullet, and
12.09 runs vLLM only as a security target. It reads `/metrics` to show that
the endpoint is exposed, and it stops there. Neither chapter says what the
numbers mean. A team that cannot read them cannot size replicas, set an alert,
or tell a slow model from a full engine.

An inference engine is a shared queue with a fixed number of slots and a
fixed cache. Under load, the engine's scheduling decides latency long before
the accelerator is busy. The model and the image matter less than the limits
around them.

The same limits are the security surface. One long prompt can fill the cache
and slow every other user. A `/metrics` endpoint tells anyone who can reach
it how deep the queue is and how full the cache is. A load test pointed at
the wrong address is an attack with a benchmark label. This chapter reads the
engine's numbers in the order the engine spends its resources. Then it sets
the controls that keep those numbers honest and the test contained.

Most numbers below come from the lab's simulator run. The lab runs
[llm-d-inference-sim v1.1.0][sim], which serves vLLM's metric names and models
a queue and a KV cache on a small kind cluster, with latencies that are
configured, not measured. Those numbers describe that model. They do not
measure vLLM on an accelerator. A second part runs real vLLM on CPU on a
GitHub Actions runner, and its output is labelled as runner output. The
chapter says which is which wherever a number could be read as a measurement.

The next two chapters carry the work on from here: autoscaling on these
signals in [12.14][c12-14] and routing across engines in
[12.15](15-inference-routing-and-multi-host-serving.md). This chapter names
them and does not teach them.

## Mental model

Follow one request through the order the engine serves it. The limits make
sense once you have seen where each request waits.

**Prefill.** The engine reads the whole prompt in one pass, writes the keys
and values for its tokens into the KV cache, and produces the first output
token. Prefill ends with that token. Time to first token (TTFT) runs from the
moment the request arrives until that token appears. It therefore includes
every second the request spent waiting before the engine started on its
prompt. A long queue shows up as a slow TTFT, even when the model itself is
fast.

**Decode.** After the first token, the engine produces one more token per step
for each running request. The gap between two tokens is the inter-token
latency. Every running request shares each step. More running requests can
slow each request's tokens, even when nothing is waiting in a queue.

**Continuous batching.** The engine does not hold a batch until every request
in it has finished. New requests join the running set between steps, as soon
as a slot is free, and finished requests leave it. The running set never grows
past `max-num-seqs`, which is the slot count. Left unset, vLLM v0.35.0 picks
the value from the hardware, in `EngineArgs.get_batch_defaults`
([arg_utils.py][s2r8]): 1024 on GPUs of 70 GiB or more other than A100 and
GB10, 256 on other GPUs, and 128 times the world size on CPU for the API
server. The 128 in [scheduler.py][sched] is only a fallback. Set the value
explicitly, and read the effective one from the startup log of the version you
run. The lab sets it to 4, so the limit is easy to see in the numbers.

**KV cache and PagedAttention.** While a request runs, the engine keeps the
keys and values of its tokens in the KV cache. The cache is a pool of blocks,
and each block holds a fixed number of tokens. The engine sizes the pool at
startup from the memory it is allowed to use. The setting is
`gpu_memory_utilization`, in [cache.py][cache]. On CUDA and ROCm, v0.35.0 by
default measures the memory actually free after warm-up and CUDA graph
capture, instead of estimating it. Setting `--kv-cache-memory-bytes` turns
that off and fixes the cache size.

PagedAttention gives each request a block table. The table maps the request's
token positions to physical blocks, and the blocks do not need to sit next to
each other in memory. The paper describes the approach as "inspired by the
classical virtual memory and paging techniques in operating systems". Read a
block table the way you read a page table. The request sees one contiguous
sequence, and the engine places the blocks wherever they fit.

The paper also says that vLLM "improves the throughput of popular LLMs by
2-4x with the same level of latency", measured against FasterTransformer and
Orca ([arXiv:2309.06180][paged]). That is the paper's claim. This chapter did
not measure it. Treat it as a citation, not as a result.

**Prefix caching.** Each KV block is hashed from its own tokens and from the
prefix before it. Two requests that begin with the same tokens therefore find
the same blocks, and the engine can skip prefill for those blocks. The hash is
sha256 by default since v0.11. Prefix caching is on by default for ordinary
generative models in v0.35.0. The command line default is `None`, and
[arg_utils.py][s2r12] resolves it from the model, so some models, and RISC-V
CPUs, turn it off. The design note is [prefix_caching.md][prefix].

A shared prefix is cheap for the second request. That is good for users and
bad for a benchmark that repeats one prompt. Part 3 of the hands-on comes back
to this. Routing requests to the engine that already holds their prefix is
covered in [12.15](15-inference-routing-and-multi-host-serving.md).

**Why the queue starts early.** The engine has two limits that this chapter
measures. One is slots, set by `max-num-seqs`. The other is cache blocks. A
third, the per-step token budget set by `max-num-batched-tokens`, also gates
what the scheduler admits in a step, and this chapter does not vary it. None
of them is a count of floating-point operations. When the slots are full, a
request waiting for one does no work at all, even if the accelerator has
compute to spare. When the cache has no free block for the next token, the
request must wait. So queueing starts when the running set reaches the slot
count, or when the cache runs out of blocks. It can start long before the
accelerator is full.

Step 5 of the lab shows the first limit. At 8 users, the engine reports 4
running requests and 4 waiting, and `vllm:kv_cache_usage_perc` is 0.125. The
cache is one-eighth full, and half the users are queued. At 4 users the cache
also reads 0.125, and nothing waits. At that load the cache is not the limit.
The slots are. Step 5b, in Part 2 of the hands-on, shows longer prompts
holding six times as much of the cache: 0.750 against 0.125.

Keep the two limits apart when you read a dashboard. A full slot count with
an empty cache means the engine needs more slots, or more replicas. A nearly
full cache with free slots means prompts are too long for the memory on hand.
The fix for each is different, and so is the security control.

**Reading the series.** `vllm:kv_cache_usage_perc` is a gauge from 0 to 1,
the share of the cache in use ([metrics design][vmetrics]), and
`vllm:num_requests_waiting` counts the queue. The metrics section below lists
the series an operator reads, and the names that changed between releases. A
dashboard that still asks for an old name reads an empty series and does not
say so.

The simulator is useful here, and it is not vLLM. It does not serve the
by-reason series that vLLM does, and it does not preempt, so its
`vllm:num_preemptions_total` stays at 0. Do not read that zero as a property
of vLLM. Check the names your engine exports, against the version you run,
before you write an alert.

## Threats and controls

The threats here belong to running an engine, not to one container. Each one
is a way the engine's numbers or its exposure can go wrong without an error
being logged.

| Threat | Control here | More in |
|---|---|---|
| Long prompts fill the cache | `--max-model-len`, gateway cap | [12.09][ch09] |
| Open `/metrics` | Default-deny, explicit allows | Step 3b, [02.06][ch0206] |
| A load test that runs on | Job deadline, k6 reaches engines only | Step 3b |
| Misleading benchmark | Unique prompts, Little's law | [06.06][ch0606] |
| Unpinned image, telemetry | Digest pin, usage stats off | [01.01][ch0101] |

**Long prompts.** Step 5b repeats the four-user run with 200-word prompts
instead of 40-word prompts. The cache reading rises from 0.125 to 0.750. TTFT
p95 rises from 242 ms to 738 ms, and throughput falls from 3.77 to 2.57
requests per second. The run had no failed requests. Longer prompts hold six
times as much cache (0.750), and they cost more prefill, which the simulator
charges at 2 ms per uncached prompt token. So latency rises and throughput
falls. The cache is not full at 0.750. With enough long prompts it would be,
and then requests would wait for blocks. This run shows the cache use rising,
and it does not show the cache limiting. A long prompt is not an error, so
nothing alerts on it by default.

Two controls bound this. `--max-model-len` caps prompt and output together,
so the engine refuses a request that asks for more. A body size cap at the
gateway refuses an oversized request before it reaches the engine at all.
[12.09][ch09] shows both in captured output: vLLM answering 400 to a
`max_tokens` above `--max-model-len`, and the gateway's 4k body cap. The lab
here sets `--max-model-len` (1024 on the simulator, 512 on vLLM) and measures
the cost of a long prompt, but it does not send an oversized request.

**Open metrics.** The engine's `/metrics` endpoint is useful to the team that
runs it, and to anyone else who can reach it. The lab places the namespace
under a default-deny NetworkPolicy. It then adds `allow-dns`,
`clients-to-engines` and `engines-from-clients`. The engines accept traffic
only from the load client and the Prometheus scraper, and they answer only
those two. Step 1 of the lab applies the four policies and lists them, and
step 3b sends a request that they must refuse and one that they must allow.
[02.06][ch0206] explains default-deny and the allow rules, and [12.09][ch09]
shows a denied `/metrics` request against vLLM itself.

**Runaway load test.** A load test is a workload that sends traffic on
purpose. The lab runs k6 as a Job with `activeDeadlineSeconds`. The Job stops
when the deadline passes, whether or not the test has finished. k6 can reach
only the engines. Step 3b shows a Pod with k6's label timing out when it asks
for the API server, so a bad script cannot load a neighbouring service. The lab
deletes the namespace after the run, which also removes the Job and its
policies. Cleanup that depends on a person remembering it is not cleanup.

**Benchmark artefacts.** A benchmark can be wrong while it runs cleanly.
Repeating one prompt lets prefix caching serve most of the prefill, so the
numbers describe the cache and not the model. Give each request its own
prompt. Then check the run with Little's law, `N = X x R`. The number of
requests in the system equals the throughput times the time each request
spends there. Step 6 of the lab found the check held within 10 percent on
k6's numbers, and within 15 percent on the engine's. A run that fails the
check has a measurement problem, whatever its latency figures say. The law
itself is taught in [06.06][ch0606].

**Unpinned images and telemetry.** An image tag can move, so the engine that
passed a test may not be the engine that runs in production. Pin the engine
and its helpers by digest, with the tag in a comment. The baseline in
[01.01][ch0101] asks for that for every third-party image. vLLM also sends
usage statistics by default. Setting `VLLM_NO_USAGE_STATS=1` turns that off.
The lab's vLLM manifests set it, and [12.09][ch09] explains the variable and
the other setting that does the same job.

Pin and bound first: the image, the slots and the cache. Then measure. A
number from an engine you have not pinned, with a cache you have not bounded,
is a number about nothing in particular.

## Diagrams

The first diagram follows one request from the HTTP call to the tokens that
come back. The second shows how one sequence's KV cache sits in blocks. Read
them before the arithmetic, so the names in the sections below have a place
in the engine.

### A request through the engine (Mermaid)

```mermaid
flowchart LR
    C[Client] --> A[API server]
    A --> W[Waiting queue]
    W -->|room under the limits| S[Scheduler]
    S --> M[Forward pass on the GPU]
    M -->|each running sequence adds a token| S
    M --> T[Tokens streamed back]
    S -->|sequence ends| F[Blocks freed]
    %% icon: A server
    %% icon: S none
```

A request waits in the queue until the scheduler has room for it. Room means
a free slot under the concurrency limit, `--max-num-seqs`, and enough free
cache blocks for the prompt. Each step runs the model once over the batch, and
every running sequence advances by one token. When a sequence finishes, its
blocks go back to the free pool for the next request.

### A sequence's blocks (ASCII)

The engine keeps the KV cache in blocks of a fixed number of tokens. The
block size is part of the cache config. vLLM v0.35.0 sets
`DEFAULT_BLOCK_SIZE` to 64 in [vllm/config/cache.py][cache], and a platform
may change an unset size. The CPU platform does: in
[vllm/platforms/cpu.py][s2r10] an unset block size becomes 128, because the CPU
attention backend accepts any multiple of 32. The lab's CPU run set no block
size, so it most likely used blocks of 128. The simulator part uses 16. A
sequence holds a list of blocks, and the
blocks do not have to sit next to each other in GPU memory. The
PagedAttention paper describes the idea as "inspired by the classical
virtual memory and paging techniques in operating systems"
([arXiv 2309.06180][paged]).

```
an illustration: one sequence of 300 tokens, blocks of 64

 block 1    block 2    block 3    block 4    block 5
+--------+ +--------+ +--------+ +--------+ +--------+
| 64 tok | | 64 tok | | 64 tok | | 64 tok | | 44 tok |
+--------+ +--------+ +--------+ +--------+ +--------+
                                              20 free
```

The sequence above holds 300 tokens in five blocks. Block 5 is only partly
full, so its last 20 slots are free, and only this sequence can use them until
it grows. The scheduler counts cache use in blocks, not in single tokens, so
a partly used block still counts as a whole one.

Prefix caching reuses blocks across requests. A full block is keyed by its own
tokens and the prefix before it, so a second request that starts with the same
tokens can use the same blocks instead of computing them again. The vLLM
design note on
[prefix caching][prefix]
describes the hash. The next section counts memory before any of this runs.

## Memory arithmetic before you choose a GPU

Formulas, not measured. The numbers below come from a model card and a formula.
No run on a GPU produced them. The 24 GiB card is an illustration, not a card
the lab used. The lab's own check, at the end of the KV cache part, runs a
much smaller model on CPU. Use the same arithmetic with the config of the model
you plan to serve.

The model in the arithmetic is a named card,
[Qwen/Qwen2.5-7B-Instruct][s2r4],
licensed under Apache-2.0. Its parameter count is 7,615,616,512 in BF16. The
model has 28 layers and 4 KV heads, and its hidden size of 3584 over 28 query
heads gives a head dimension of 128. The card's config sets the context
window, `max_position_embeddings`, at 32,768.

### Weights

Weights take the parameter count times the bytes each parameter takes, plus
some overhead that the formula leaves out. The rows below give the raw
product. The GiB column divides bytes by 1,073,741,824.

| Format | Bytes per parameter | Weight bytes | GiB |
|---|---|---|---|
| BF16 or FP16 | 2 | 15,231,233,024 | 14.19 |
| FP8 | 1 | 7,615,616,512 | 7.09 |
| INT4 | 0.5 | 3,807,808,256 | 3.55 |

A real load needs more than these rows. The activations and the buffers take
memory too, and neither is in the table. That overhead is a separate term, and
you measure it on your own hardware. For planning, the table gives the floor.
The weights alone fill much of a small card, which is why the format matters
first.

### The KV cache per token

Each token stores one key and one value at every layer, for every KV head.
So the bytes per token are 2 (one key, one value) times the layers, times the
KV heads, times the head dimension, times the bytes per value.

For the named card, the formula gives 2 x 28 x 4 x 128 x 2 = 57,344 bytes per
token, which is 56 KiB. One sequence at the full 32,768-token window takes
32,768 x 57,344 = 1,879,048,192 bytes, or 1.75 GiB. Serving many such
sequences at once is what fills the cache, so the next part counts how much
room the cache gets.

The formula can be checked against a log. The lab's CPU run serves
[SmolLM2-135M-Instruct][s2r5]
at commit 12fd25f77366fa6b3b4b768ec3050bf629380bac. Its config has 30 layers,
9 attention heads, 3 KV heads and a hidden size of 576, so the head dimension
is 576 / 9 = 64. The weights are bfloat16, but the lab serves the model with
`--dtype float32`, so each value takes 4 bytes. The bytes per token are
2 x 30 x 3 x 64 x 4 = 46,080.

The lab sets `VLLM_CPU_KVCACHE_SPACE=1`, which is one GiB of cache. That is
the legacy variable, and the knobs section says why the lab uses it. The
output below is step 5 of the runner part, which Part 6 of the hands-on
describes. It is runner output, not reproducible on a small host, because the
vLLM server needs more memory and disk than a small host has. The first block
filters the server's startup log. One stray log fragment, "GiB for KV cache on
node 0.", is left out and marked with a `# ...` line.

```bash
kubectl -n "$NS" logs deploy/vllm | grep -E 'GPU KV cache size|Maximum concurrency|KV cache|block_size' | sed 's/^.*) //' | head -8
```

Runner, not reproducible on a small host:

<!-- gate: output -->
```
INFO 12-12 18:29:33 [utils.py:428] Using LBHNC KV cache layout.
# ...
INFO 12-12 18:30:48 [kv_cache_utils.py:1218] CPU KV cache size: 23,296 tokens, Maximum concurrency for 512 tokens per request: 45.50x
```

```bash
jq -c '{layers: .num_hidden_layers, heads: .num_attention_heads, kv_heads: .num_key_value_heads, hidden: .hidden_size}' model/config.json
awk 'BEGIN{b=2*30*3*64*4; printf "KV bytes per token = 2 x 30 x 3 x 64 x 4 = %d\n", b; printf "VLLM_CPU_KVCACHE_SPACE=1 (GiB) holds 1073741824 / %d = %.0f tokens\n", b, 1073741824/b}'
```

Runner, not reproducible on a small host:

<!-- gate: output -->
```
{"layers":30,"heads":9,"kv_heads":3,"hidden":576}
KV bytes per token = 2 x 30 x 3 x 64 x 4 = 46080
VLLM_CPU_KVCACHE_SPACE=1 (GiB) holds 1073741824 / 46080 = 23302 tokens
```

The formula predicts 1,073,741,824 / 46,080 = 23,301.7 tokens. The awk line
rounds that to 23302. The log reports 23,296 tokens. The log does not print
the block size, so this reading rests on the source: the CPU platform replaces
an unset block size with 128, so the run most likely used blocks of 128. In
blocks, the formula's figure is 23,301.7 / 128 = 182.04, and the engine
allocates whole blocks. 182 whole blocks hold 182 x 128 = 23,296 tokens, so
the six-token gap is the remainder. A block size of 64 would give 364.09
blocks and the same 23,296 tokens, so the log cannot tell the two apart. The
prefix counters in Part 6 can, as runner step 8 shows. The concurrency line
agrees with the same count: 23,296 tokens divided by 512 tokens per request is
45.50.

### What is left for the cache

The weights load first. The engine then takes a share of the card's memory
set by `--gpu-memory-utilization`, and whatever the weights do not use is left
for the KV cache. On an illustrative 24 GiB card at 0.90, the engine's share is
21.6 GiB. That setting is one you choose. It is not the default, and the knobs
below give the default. The table is the arithmetic for an explicit setting.
The default on CUDA is measured and not estimated, and
`--kv-cache-memory-bytes` overrides both.

| Weights | Left for cache | Tokens in cache | Full 32,768-token sequences |
|---|---|---|---|
| BF16 (14.19 GiB) | 7.41 GiB | 138,839 | 4.2 |
| FP8 (7.09 GiB) | 14.51 GiB | 271,644 | 8.3 |
| INT4 (3.55 GiB) | 18.05 GiB | 338,047 | 10.3 |

The token counts come from the exact byte counts, before activations. So the
real number is lower, by an amount the formula does not give. With BF16
weights, the card holds about 4.2 full-length sequences. Halving the weight
bytes with FP8 nearly doubles the room for tokens, and INT4 leaves
2.4 times the room that BF16 leaves.

Batch size is bounded by cache growth, not by weights. Once the weights are
loaded, the number of sequences that can run at once depends on how many
tokens their caches hold together. Short prompts and short outputs fit many
more sequences than the full-length count suggests. A cap such as
`--max-num-seqs` limits the batch by count, and the cache limits it by
tokens. Check both before you pick a GPU or a context length.

[12.17](17-serving-a-model-on-several-gpus.md) carries this arithmetic to a model
split over several GPUs: the weights and the cache each card holds, and which
tensor-parallel degrees the model accepts.

### What quantization trades

Quantization stores weights, and sometimes activations, in fewer bits. Two
names in the vLLM quantization page carry the meaning. W8A8 means 8-bit weights
with 8-bit activations, and W4A16 means 4-bit weights with 16-bit activations.
The page lists FP8 W8A8, INT4 W4A16 and INT8 W8A8, the last made with LLM
Compressor. It says quantization trades model precision for a smaller memory
footprint ([vLLM quantization][s2r6]).

The paper at [arXiv 2411.02355][s2r7] measures
the trade. It calls FP8 W8A8 "effectively lossless". It puts the INT8 W8A8
accuracy drop at 1 to 3 percent with tuning, and it says INT4 W4A16 is
"rivaling 8-bit". For synchronous use, the paper finds W4A16 the most
cost-efficient choice. For asynchronous continuous batching, it finds W8A8
the better fit.

Quantizing the weights does not shrink the cache. The formulas in this section
keep the cache at 2 bytes per value. The `--kv-cache-dtype` setting changes
that, and it is a separate choice from the weight format. The lab's CPU run
uses no quantized model, so the trade above is cited, not measured here.

## The knobs an operator sets

These settings move the arithmetic above. The defaults in the table are the
ones for vLLM v0.35.0. Where this chapter has not checked a default, the table
says so, and you should set the value yourself.

| Setting | Sets | Default |
|---|---|---|
| `--max-num-seqs` | most sequences in one step | by hardware, see below |
| `--max-num-batched-tokens` | most tokens scheduled in one step | by hardware, see below |
| `--max-model-len` | prompt plus output, in tokens | not pinned here |
| `--gpu-memory-utilization` | share of GPU memory used | see below |
| `VLLM_CPU_KVCACHE_SPACE` | CPU KV cache size, in GiB (legacy) | unset: no override |
| `--enable-prefix-caching` | reuse of cached prefix blocks | on for most models |
| `--no-enable-prefix-caching` | turns that reuse off | not set |
| `--kv-cache-dtype` | data type of cached keys and values | not pinned here |
| `--quantization` | weight quantization method | not pinned here |
| `--tensor-parallel-size` | GPUs that split one model | not run here |

The sources for the defaults, and what each setting means in practice:

- `--max-num-seqs` is the concurrency limit the scheduler enforces. Unset,
  the engine fills it in by hardware, in `EngineArgs.get_batch_defaults`
  ([vllm/engine/arg_utils.py lines 3006 to 3105][s2r8]). The value is 1024 on
  GPUs of 70 GiB or more other than A100 and GB10, so an H100 or H200 gets
  1024. Other GPUs get 256. On CPU, the API server gets 128 times the world
  size, and `performance_mode=throughput` doubles an unset value. The 128 in
  `scheduler.py` is only a fallback, and its own docstring says it is mainly
  for testing. Do not size a GPU from 128. Set the value explicitly. The
  lab's runs set it, so they never show the unset default being picked.
  The lab sets it to 4, on both engines, and that moves the queue: the sweep
  in Part 2 shows waiting requests only above 4 users. Chapter
  [12.09](09-securing-llm-serving-and-model-supply-chain.md) explains its own
  value of 4 for the CPU run and why that value is a sizing choice, not a
  security control.
- `--max-num-batched-tokens` caps the tokens the scheduler puts in one step,
  which includes the prompt tokens of requests still in prefill. Unset, it
  also comes from `get_batch_defaults`: 2048 for the API server on most GPUs,
  8192 on 70 GiB and larger non-A100 GPUs, and 2048 times the world size on
  CPU. It is a third scheduling limit next to slots and cache blocks. This
  chapter does not vary it and does not measure it.
- `--max-model-len` caps the prompt and the output together. Set it to the
  longest context you will serve. Each sequence that reaches the longer
  length takes more cache, as the per-token formula shows. The simulator
  runs with 1024 and vLLM with 512. In Part 2, step 5b shows what longer
  prompts do to the cache under the same limit.
- `--gpu-memory-utilization` takes a value in (0, 1]. When it is unset, the
  default is 1.0 with the extensible KV cache, which is on by default on CUDA
  and ROCm unless `--kv-cache-memory-bytes` is set. Otherwise the default is
  0.92. The rules are in [vllm/config/cache.py lines 186 and 220 to
  236][s2r9]. The 0.90 in the arithmetic above is a choice, not this default.
- `VLLM_CPU_KVCACHE_SPACE` sets the CPU KV cache in GiB, and it is a legacy
  setting. The CPU install guide lists its default as `0`, which means vLLM
  does not override the KV cache size through it, and says to use
  `--kv-cache-memory-bytes` instead. [vllm/platforms/cpu.py][s2r10] marks it
  `# Legacy setting` and applies it only when the variable is present. A
  comment in `vllm/envs.py` mentions 4 GB, and the code does not do that. The
  guide also says a larger value lets vLLM run more requests in parallel. The
  lab sets the variable to 1 because [12.09][ch09] does, and that gives the
  23,296-token cache shown above. On a new setup, prefer
  `--kv-cache-memory-bytes`.
- Prefix caching is on by default for ordinary generative models, and the
  default depends on the model and the platform. The flag
  `--enable-prefix-caching` has a command line default of `None`.
  `_set_default_chunked_prefill_and_prefix_caching_args` in
  [vllm/engine/arg_utils.py lines 3107 to 3150][s2r12] sets it to the model's
  `is_prefix_caching_supported`, and the same file forces it off on RISC-V
  CPUs. The `enable_prefix_caching: bool = True` in
  [vllm/config/cache.py line 271][s2r11] is not what decides it. To turn the
  cache off, for a benchmark that repeats one prompt, pass
  `--no-enable-prefix-caching`.
- `--kv-cache-dtype` sets the type of the cached keys and values. It is the
  only knob here that changes the 2-byte value in the per-token formula.
- `--quantization` names the quantization method, for example FP8 or INT4,
  for the model you load.
- `--tensor-parallel-size` splits one model across GPUs. This chapter names it
  and does not run it. Multi-host serving belongs to
  [12.15](15-inference-routing-and-multi-host-serving.md).

Other engines and techniques are worth reading about once these arithmetic
checks are clear to you. SGLang is an open-source inference framework under
Apache-2.0, with its code at
[github.com/sgl-project/sglang][s2r13].
TensorRT-LLM is NVIDIA's open-source library for LLM inference on NVIDIA GPUs,
mostly under Apache 2.0 with some parts under the NVIDIA Software License, at
[github.com/NVIDIA/TensorRT-LLM][s2r14]. The
[engine table in 12.19](19-planning-an-llm-serving-fleet.md#engine-table)
sets their metric names beside the vLLM series used here.
Speculative decoding is aimed at a different problem. The vLLM design note
says it helps reduce inter-token latency under medium-to-low request rates
and memory-bound workloads, and it names EAGLE, MTP and draft models as the
best options
([speculative decoding][s2r15]).
None of the three runs in this chapter's lab.

## The metrics an operator reads

An inference engine serves its metrics on `/metrics` in Prometheus text
format. The lab has no GPU. Its engines are llm-d-inference-sim v1.1.0,
which serves vLLM's metric names. The names below are checked against
vLLM v0.35.0 and against the simulator's own list.

| Name | Type | Meaning |
|---|---|---|
| `vllm:num_requests_running` | gauge | Requests in the batch |
| `vllm:num_requests_waiting` | gauge | Requests queued, not running |
| `vllm:kv_cache_usage_perc` | gauge | KV cache in use, 0 to 1 |
| `vllm:time_to_first_token_seconds` | histogram | Wait for the first token |
| `vllm:inter_token_latency_seconds` | histogram | Gap between tokens |
| `vllm:generation_tokens_total` | counter | Output tokens generated |
| `vllm:prefix_cache_hits_total` | counter | Prompt tokens from cache |
| `vllm:prefix_cache_queries_total` | counter | Prompt tokens looked up |
| `vllm:e2e_request_latency_seconds` | histogram | Request start to last token |
| `vllm:request_queue_time_seconds` | histogram | Queue wait before running |

`vllm:kv_cache_usage_perc` is a fraction, not a percentage. Despite the `perc`
in its name, 0.5 means half of the KV cache is in use ([metrics
design][vmetrics]).

`vllm:time_to_first_token_seconds` includes queue time ([simulator
metrics][simmetrics]). A request that waits for a free slot shows up in this
histogram, even when the engine is quick once the request starts. It is the
first number to read when users say a chat feels stuck.

The two prefix cache counters count prompt tokens, not requests. Their
ratio is the share of prompt tokens served from the cache. The lab's
recording rules compute that ratio over 30 seconds.

The lab reads the names from the engine itself. Step 3 of the lab
(`labs/12-13.sh`, Part 1 of the hands-on below) lists the name and type of
every `vllm:` series that the first simulated engine serves. There are 25 of
them, and the table above names the ten an operator reads first.

### Names that changed

`gpu_cache_usage_perc` is gone. vLLM v0.35.0 has no name of that form in
`vllm/v1/metrics/loggers.py` ([source][loggers]). The
metric is `vllm:kv_cache_usage_perc` now. A later vLLM change that fixes the
project's own Grafana dashboard ([PR 27133][pr27133]) confirms that the old
name is outdated. That change edits dashboard JSON, and it is not the rename
itself. A dashboard or alert that
still queries the old name shows no data and raises no error. An empty panel
is the only sign, so check the names after an upgrade.

Step 3 of the lab counts the old series, and the by-reason series below, in
a saved scrape of the engine. Both counts are 0, and Part 1 shows the output.
The simulator emits neither series. That zero is the simulator's output, not
a statement about vLLM, and it is why this chapter cannot show the
by-reason series running.

vLLM's own metrics design document sets out a deprecation policy for metrics
and records one that was removed and noticed late
([metrics design][vmetrics]). That is a reason to read the release notes
before an engine upgrade, and to check the names after it.

`vllm:num_requests_waiting_by_reason` is a v0.35.0 series (lines 561 to
568 of [`loggers.py`][loggers]). It splits the waiting count by reason. The
source describes `capacity` as waiting for scheduling capacity and `deferred`
as deferred by transient constraints (LoRA budget, KV transfer, blocked
status), and it says the reasons add up to `vllm:num_requests_waiting`. The
simulator lists no such series, so the lab does not show it. Where the series
is missing, read `vllm:num_requests_waiting` alone.

### Three causes of queueing

A request waits for one of three reasons. The waiting count alone does not
say which one applies.

- **The batch is full.** The engine runs at most `--max-num-seqs` requests
  at once. Step 2 of the lab starts the first engine with
  `--max-num-seqs=4`, and the load sends more users than that. The lab shows
  this cause.
- **No free cache block.** The KV cache has no room for the next block, so
  the request waits, or a running request is preempted to make room. The
  count of preemptions is `vllm:num_preemptions_total`. The simulator never
  preempts, so its counter reads 0 and this cause cannot appear in the lab.
- **Deferred.** A transient constraint, the `deferred` reason in the
  by-reason series above. The lab does not reach it.

When the queue grows, check `vllm:num_requests_running` first. If it sits at
the batch limit, the batch is full. If not, look at the cache usage and the
preemption counter.

## Inference SLIs

An SLI is a measure you can state for users. For a streamed answer, this
chapter works with six:

- **Time to first token.** The wait before the first token arrives.
- **Inter-token latency.** The gap between tokens after the first. It sets how
  fast the text streams.
- **Tokens per second.** Output tokens per second, from
  `vllm:generation_tokens_total`.
- **Error rate.** The share of requests that fail. The lab's k6 script sets
  `http_req_failed: ['rate<0.01']` ([k6 thresholds][k6thr]), so a run fails at
  1% or more.
- **Queue time.** The time a request waits before it runs.
- **Goodput.** The guide's own definition: the share of requests that meet the
  time-to-first-token target and the inter-token target together. A request
  with a fast first token and a long stall does not count as good.

### Why the request latency histogram does not fit

Chapter 06.07 builds its latency objective on a histogram of request
duration. That fits a response that arrives whole. A streamed response is not
finished until its last token, so the histogram blends a slow first token
with the time to stream the rest. It cannot say how long the user waited
before anything appeared. The engine exports
`vllm:e2e_request_latency_seconds`, but it is the wrong input for an
objective about the first token.

The example objective for the rest of this section: 95% of first tokens
arrive in under 0.5 seconds. The error budget is the other 5%, so the budget
is 0.05.

## A burn-rate alert on time to first token

This alert uses the method of chapter 06.07. Its
[burn rate][burn-rate] and
[burn-rate alerts with exact windows][burn-rate-exact] sections explain the
factor 14.4 and the two windows. This section does not derive them again.
It shows how the rules are written for time to first token.

The lab's rules file is short. Each recording rule feeds the alert:

```bash
cat rules.yml
```

<!-- gate: output -->
```text
groups:
  - name: llm-sli
    rules:
      - record: llm:ttft_bad:ratio_rate1m
        expr: |
          1 - sum by (job) (rate(vllm:time_to_first_token_seconds_bucket{le="0.5"}[1m]))
              / sum by (job) (rate(vllm:time_to_first_token_seconds_count[1m]))
      - record: llm:ttft_bad:ratio_rate5s
        expr: |
          1 - sum by (job) (rate(vllm:time_to_first_token_seconds_bucket{le="0.5"}[5s]))
              / sum by (job) (rate(vllm:time_to_first_token_seconds_count[5s]))
      - record: llm:ttft:p95_30s
        expr: |
          histogram_quantile(0.95, sum by (job, le) (rate(vllm:time_to_first_token_seconds_bucket[30s])))
      - record: llm:itl:mean_30s
        expr: |
          sum by (job) (rate(vllm:inter_token_latency_seconds_sum[30s]))
          / sum by (job) (rate(vllm:inter_token_latency_seconds_count[30s]))
      - record: llm:tokens_per_second:rate30s
        expr: sum by (job) (rate(vllm:generation_tokens_total[30s]))
      - record: llm:prefix_cache_hit:ratio_rate30s
        expr: |
          sum by (job) (rate(vllm:prefix_cache_hits_total[30s]))
          / sum by (job) (rate(vllm:prefix_cache_queries_total[30s]))
  - name: llm-alerts
    rules:
      - alert: LLMTTFTBudgetBurnPage
        expr: |
          llm:ttft_bad:ratio_rate1m > (14.4 * 0.05)
          and llm:ttft_bad:ratio_rate5s > (14.4 * 0.05)
        labels: {severity: page}
```

Each of the first two records is one minus the `le="0.5"` bucket rate divided
by the count rate, over its window. The result is the share of first tokens
slower than 0.5 seconds, which is the bad share of the budget.

The alert pages when both ratios are above `14.4 x 0.05`, which is 0.72.
Requiring both windows keeps a short spike from firing the page alone, and
lets the page clear quickly once the spike ends.

The windows are 1 minute and 5 seconds. They are not the longer windows of
06.07's 30 day budget. A lab lasts minutes, so its load has to be long enough
to read and its windows short enough to fire inside it. Choose windows that
match your own budget period when you copy the rule to a real service.

A `[5s]` window holds samples only if Prometheus scrapes often enough.
`rate()` needs at least two samples inside the range, so a 5 second window
needs a scrape interval of 2 seconds or less. The lab's `prometheus.yml` sets
1 second for both scraping and rule evaluation:

```bash
cat prometheus.yml
```

<!-- gate: output -->
```text
global: {scrape_interval: 1s, evaluation_interval: 1s}
rule_files: [/etc/prometheus/rules.yml]
scrape_configs:
  - job_name: sim-a
    static_configs: [{targets: ["sim-a:8000"]}]
  - job_name: sim-b
    static_configs: [{targets: ["sim-b:8000"]}]
```

With the default 15 second scrape, the 5 second ratio has no value, the
`and` is never true, and the page never fires, with no error. If you copy
the rules to a real Prometheus, scale the windows with your own scrape
interval: each window must hold two or more samples.

The rule needs a bucket with `le="0.5"`. If the histogram has no bucket at
that boundary, the expression returns no series and the alert never fires,
with no error. Check the engine's `/metrics` for the bucket before you copy
the rule to another engine.

Part 1 of the hands-on creates the ConfigMap that Prometheus reads this file
and `prometheus.yml` from. Part 5 runs the alert under load and shows its
state before, during and after. The short version of what it shows: the alert
fires about 21 seconds into 16 users, and it clears once the load ends,
because the 5 second ratio has no value when no first token arrives.

### The other SLI rules

The rules file also holds four recording rules that are not alerts:

- `llm:ttft:p95_30s` is the 95th percentile of time to first token over 30
  seconds, from the bucket rates.
- `llm:itl:mean_30s` is the mean inter-token latency over 30 seconds.
- `llm:tokens_per_second:rate30s` is the output token rate over 30 seconds.
- `llm:prefix_cache_hit:ratio_rate30s` is the share of prompt tokens served
  from the prefix cache over 30 seconds.

These are 30 second rates, so they need traffic in the window. An idle engine
gives them no value. That is why the lab's step 11 reads them 40 seconds into
the overload, not at rest. Its output is shown in Part 5.

## Hands-on: a simulated engine under a concurrency sweep

**Run it with its script.** The blocks below show what
[labs/12-13.sh](../examples/security-lab/labs/12-13.sh) runs, and in Part 6
what [labs/12-13-vllm.sh](../examples/security-lab/labs/12-13-vllm.sh) runs,
so do not paste them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/12-13.sh`, and for Part 6
`bash full-guide/examples/security-lab/labs/12-13-vllm.sh`.

Run this only against a cluster you own. The lab refuses to run unless the
kubectl context starts with `kind-`.

This section runs model servers with no GPU in them. The engine is
llm-d-inference-sim v1.1.0, a simulator that serves the chat completions
endpoint and the vllm: metric names that vLLM serves. It waits for the time it
is configured to take instead of running a model. So the numbers show how the
queue, the KV cache and latency move when the number of slots is fixed. They
say nothing about how fast a real model runs.

Part 1 starts two engines with four slots each, and one Prometheus that
evaluates the recording rules. It checks the metric names the engine serves.
Part 2 runs a closed-model sweep from 1 to 16 users, reads the queue and the
cache from Prometheus, and checks the results with Little's law.

### Lab header

- **Tier:** A. Run it only against clusters you own.

- **Cluster:** kind, one node, Kubernetes v1.37.0. The client tools are
  kubectl v1.37.2 and kind v0.33.0.

- **Scripts and evidence:** two scripts and one evidence file. The lab script
  is [12-13.sh](../examples/security-lab/labs/12-13.sh), with 13 numbered
  steps, and it runs the simulator. The second script,
  [12-13-vllm.sh](../examples/security-lab/labs/12-13-vllm.sh), has 10 steps
  and runs real vLLM on CPU. The evidence file,
  [12-13.txt](../examples/security-lab/evidence/12-13.txt), holds both
  recordings. Steps 1 to 13 are quoted in Parts 1 to 5, The footprint
  and Cleanup.

- **Main part:** recorded as "Local recording" on the lab host, which runs
  Ubuntu 26.04.1 LTS with kernel 7.0.0-38-generic, 4 vCPU, about 7 GiB of
  memory and Docker 29.8.2. The local harness ran the lab.

- **Runner part:** recorded on a GitHub Actions runner with 4 vCPU and about
  16 GiB of memory, in [this run][s4r1]. Part 6 covers it.

- **Images:** each is pinned by digest: llm-d-inference-sim v1.1.0
  ([release][s4r2]), k6 2.4.0 ([release][s4r3]) and Prometheus v3.17.0
  ([release][s4r4]). The digests are on lines 43 to 45 of the lab script.

- **Memory:** the engine's node container used 1.06 to 1.09 GiB during the
  16-user run, and 742 MiB after the load ended.

- **Cleanup:** the lab ends by removing the namespace p12-13-infer.

- **What did not work the first time.** The lab-host script took three
  recordings. The first had no longer-prompt comparison, which is step 5b
  now, and it read the SLI rules at rest in step 11. Step 11 now reads them
  40 seconds into the overload, because the 30 second rates have no value
  when the engine is idle. The runner part took three runs, and the first two
  never got a ready server. Part 6 tells that story.

### Part 1: two engines, one Prometheus, and the metric names

**Step 1.** The kubectl context is kind-lab-12-13. The lab starts in its own
namespace, p12-13-infer, and the commands below use it as `NS`. The namespace
carries the `restricted` Pod Security label and four NetworkPolicies: a
default deny, an allow for DNS, and two that connect the clients to the
engines. The `restricted` level is taught in
[05.02](../05-security/02-pod-security.md). The two client policies select
Pods by the `app` label, so only k6 and Prometheus can reach the engines, and
only the engines accept them.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p12-13-infer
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
metadata: {name: default-deny, namespace: p12-13-infer}
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: p12-13-infer}
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: clients-to-engines, namespace: p12-13-infer}
spec:
  podSelector: {matchExpressions: [{key: app, operator: In, values: [k6, prom]}]}
  policyTypes: ["Egress"]
  egress:
    - to: [{podSelector: {matchLabels: {app: sim}}}]
      ports: [{protocol: TCP, port: 8000}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: engines-from-clients, namespace: p12-13-infer}
spec:
  podSelector: {matchLabels: {app: sim}}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector: {matchExpressions: [{key: app, operator: In, values: [k6, prom]}]}
      ports: [{protocol: TCP, port: 8000}]
```

```bash
kubectl apply -f namespace.yaml
kubectl get ns "$NS" -L pod-security.kubernetes.io/enforce
kubectl -n "$NS" get networkpolicy
```

<!-- gate: output -->
```
namespace/p12-13-infer created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-dns created
networkpolicy.networking.k8s.io/clients-to-engines created
networkpolicy.networking.k8s.io/engines-from-clients created
NAME           STATUS   AGE   ENFORCE
p12-13-infer   Active   0s    restricted
NAME                   POD-SELECTOR       AGE
allow-dns              <none>             1s
clients-to-engines     app in (k6,prom)   1s
default-deny           <none>             1s
engines-from-clients   app=sim            1s
```

**Step 2.** Two engines run the same manifest, `sim.yaml`, with one value
changed. The `envsubst` lines fill in the name and the inter-token latency.
sim-a takes 25 ms per output token and sim-b takes 45 ms. Only those two
values differ between the engines. The manifest below carries the baseline
from [01.01](../01-core-workloads/01-pods.md#baseline): a numeric non-root
user, a read-only root filesystem with `/tmp` as an `emptyDir`, every
capability dropped, the default seccomp profile, no ServiceAccount token, its
own ServiceAccount, and requests with a memory limit.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: sim-a, namespace: p12-13-infer}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: sim-a, namespace: p12-13-infer}
spec:
  replicas: 1
  selector: {matchLabels: {app: sim, sim: sim-a}}
  template:
    metadata: {labels: {app: sim, sim: sim-a}}
    spec:
      serviceAccountName: sim-a
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: engine
          image: ghcr.io/llm-d/llm-d-inference-sim:v1.1.0@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617 # v1.1.0
          args:
            - --model=chat-sim
            - --port=8000
            - --max-num-seqs=4
            - --max-model-len=1024
            - --latency-calculator=per-token
            - --prefill-overhead=30ms
            - --prefill-time-per-token=2ms
            - --inter-token-latency=25ms
            - --time-factor-under-load=1.5
            - --enable-kvcache
            - --kv-cache-size=64
            - --block-size=16
          env:
            - name: POD_IP
              valueFrom: {fieldRef: {fieldPath: status.podIP}}
          ports: [{containerPort: 8000, name: http}]
          readinessProbe: {httpGet: {path: /health/ready, port: 8000}, periodSeconds: 2}
          resources:
            requests: {cpu: 100m, memory: 64Mi}
            limits: {memory: 128Mi}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: sim-a, namespace: p12-13-infer}
spec:
  selector: {app: sim, sim: sim-a}
  ports: [{port: 8000, name: http}]
```

The block is `sim.yaml` for sim-a, as `envsubst` fills it in. In the script the
file holds `${NAME}`, `${ITL}` and `${SIM_IMAGE}` in those places, so one
file serves both engines. For sim-b the name becomes `sim-b` and the
inter-token latency `45ms`.

The simulator's latencies are configured, not measured. Prefill takes 30 ms
plus 2 ms for each uncached token, each output token takes 25 ms, and the load
factor under full load is 1.5. The flags are the simulator's own, as its
[configuration reference][s4r5] lists them. Boolean flags take `--flag` or
`--flag=false`, never `--flag false`.

The recording rules and the burn-rate alert are in `rules.yml`, shown in
full in the metrics section above. The ConfigMap is built from that file and
from `prometheus.yml`, which is script-only (see the note after the Pod list).

```bash
kubectl -n "$NS" create configmap prom-config --from-file=prometheus.yml --from-file=rules.yml
NAME=sim-a ITL=25ms envsubst '$NAME $ITL $SIM_IMAGE' <sim.yaml | kubectl apply -f - | grep -E 'deployment|service/'
NAME=sim-b ITL=45ms envsubst '$NAME $ITL $SIM_IMAGE' <sim.yaml | kubectl apply -f - | grep -E 'deployment|service/'
envsubst '$PROM_IMAGE' <prom.yaml | kubectl apply -f - | grep -E 'deployment|service/'
kubectl -n "$NS" rollout status deploy/sim-a --timeout=240s
kubectl -n "$NS" rollout status deploy/sim-b --timeout=240s
kubectl -n "$NS" rollout status deploy/prom --timeout=240s
```

<!-- gate: output -->
```
configmap/prom-config created
deployment.apps/sim-a created
service/sim-a created
deployment.apps/sim-b created
service/sim-b created
deployment.apps/prom created
Waiting for deployment "sim-a" rollout to finish: 0 of 1 updated replicas are available...
deployment "sim-a" successfully rolled out
Waiting for deployment "sim-b" rollout to finish: 0 of 1 updated replicas are available...
deployment "sim-b" successfully rolled out
deployment "prom" successfully rolled out

check: the engines and Prometheus are ready: ok
```

The arguments the first engine was started with:

```bash
kubectl -n "$NS" get deploy sim-a -o jsonpath='{.spec.template.spec.containers[0].args}' | jq -c .
```

<!-- gate: output -->
```
["--model=chat-sim","--port=8000","--max-num-seqs=4","--max-model-len=1024","--latency-calculator=per-token","--prefill-overhead=30ms","--prefill-time-per-token=2ms","--inter-token-latency=25ms","--time-factor-under-load=1.5","--enable-kvcache","--kv-cache-size=64","--block-size=16"]
```

The Pods, with the engines ready:

```bash
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,SIM:.metadata.labels.sim,READY:.status.containerStatuses[0].ready,PHASE:.status.phase
```

<!-- gate: output -->
```
NAME                     SIM      READY   PHASE
prom-575489447d-8sm4d    <none>   true    Running
sim-a-8546dbc96f-xjphb   sim-a    true    Running
sim-b-5b8ddc46b8-55wxc   sim-b    true    Running
```

The Prometheus Deployment (`prom.yaml`), its `prometheus.yml`, the k6 Job
(`k6-job.yaml`) and the probe Pod (`probe.yaml`) are script-only. They are in
the [lab script](../examples/security-lab/labs/12-13.sh) and are not repeated
here. [06.06](../06-production-readiness/06-capacity-and-cost.md) does the
same for its load lab. Both carry the same baseline as `sim.yaml`. The k6 Job
also sets `activeDeadlineSeconds: 300` and `backoffLimit: 0`, so a hung test
ends by itself, and its Pod runs as a numeric non-root user with its own
ServiceAccount and no token.

Two helpers of the script appear in the commands below. `engine NAME PATH`
fetches a path from an engine from inside the Prometheus Pod, with
`kubectl exec deploy/prom -- wget -qO- http://NAME:8000PATH`. That is also the
route the NetworkPolicy allows. `prom_q QUERY` runs an instant query against
the same Prometheus and prints the first value.

**Step 3.** One request first. The engine answers with the token usage, and
`cached_tokens` is 0 on this first request.

```bash
kubectl -n "$NS" exec deploy/prom -- wget -qO- --header 'Content-Type: application/json' \
  --post-data '{"model":"chat-sim","max_tokens":8,"min_tokens":8,"messages":[{"role":"user","content":"What does a KV cache hold?"}]}' \
  http://sim-a:8000/v1/chat/completions | jq -c '{model, usage: .usage, finish: .choices[0].finish_reason}'
```

<!-- gate: output -->
```
{"model":"chat-sim","usage":{"prompt_tokens":12,"completion_tokens":8,"total_tokens":20,"prompt_tokens_details":{"cached_tokens":0}},"finish":"length"}
```

Next, the metric names the engine serves. The check compares them with the
names the rules read. The simulator's metric list is in its [metrics
reference][simmetrics], and vLLM's own list is in its [metrics design
document][vmetrics].

```bash
engine sim-a /metrics | grep -E '^# TYPE vllm:' | sed 's/^# TYPE //' | sort | head -40
```

<!-- gate: output -->
```
vllm:cache_config_info gauge
vllm:e2e_request_latency_seconds histogram
vllm:generation_tokens_total counter
vllm:inter_token_latency_seconds histogram
vllm:kv_cache_usage_perc gauge
vllm:num_preemptions_total counter
vllm:num_requests_running gauge
vllm:num_requests_waiting gauge
vllm:prefix_cache_hits_total counter
vllm:prefix_cache_queries_total counter
vllm:prompt_tokens_by_source_total counter
vllm:prompt_tokens_cached_total counter
vllm:prompt_tokens_total counter
vllm:request_decode_time_seconds histogram
vllm:request_generation_tokens histogram
vllm:request_inference_time_seconds histogram
vllm:request_max_num_generation_tokens histogram
vllm:request_params_max_tokens histogram
vllm:request_prefill_time_seconds histogram
vllm:request_prompt_tokens histogram
vllm:request_queue_time_seconds histogram
vllm:request_success_total counter
vllm:request_time_per_output_token_seconds histogram
vllm:time_per_output_token_seconds histogram
vllm:time_to_first_token_seconds histogram

check: the engine serves the current metric names: ok
```

Two names that older guides use are not served. vLLM renamed
`gpu_cache_usage_perc` to `kv_cache_usage_perc`, and the simulator does not
serve `num_requests_waiting_by_reason`, which vLLM v0.35.0 adds with the
reasons `capacity` and `deferred`. The rules read `num_requests_waiting`,
which both serve.

```bash
echo "gpu_cache_usage_perc series on the engine: $(grep -c gpu_cache_usage_perc metrics0.txt)"
echo "num_requests_waiting_by_reason series on the engine: $(grep -c num_requests_waiting_by_reason metrics0.txt)"
```

<!-- gate: output -->
```
gpu_cache_usage_perc series on the engine: 0
num_requests_waiting_by_reason series on the engine: 0
```

**Step 3b.** The policies from step 1 should refuse some requests and allow
others, and until now nothing has tested them. The step starts two throwaway
Pods from the Prometheus image, which has a BusyBox `wget`. `other` carries
the label `app=other`, so no allow rule selects it. `k6-probe` carries
`app=k6`, the label of the k6 Job's Pod, so it gets the same egress rule as
k6. Both run under the `restricted` baseline. `probe.yaml` is script-only: it
is in the lab script, and it carries the baseline, with
`enableServiceLinks: false`, a `sleep 600` command and the label from `APP`.

```bash
NAME=other APP=other envsubst '$NAME $APP $PROM_IMAGE' <probe.yaml | kubectl apply -f -
NAME=k6-probe APP=k6 envsubst '$NAME $APP $PROM_IMAGE' <probe.yaml | kubectl apply -f -
kubectl -n "$NS" wait --for=condition=Ready pod/other pod/k6-probe --timeout=120s
sleep 5
kubectl -n "$NS" get pods -l 'app in (other,k6)' -L app
```

<!-- gate: output -->
```
pod/other created
pod/k6-probe created
pod/other condition met
pod/k6-probe condition met
NAME       READY   STATUS    RESTARTS   AGE   APP
k6-probe   1/1     Running   0          6s    k6
other      1/1     Running   0          6s    other
```

The `probe` helper runs one `wget` with a 3 second timeout from the named Pod
and prints the first line of the reply, or the error, and the time it took.
Four requests follow: Prometheus to an engine, `k6-probe` to an engine, `other`
to an engine, and `k6-probe` to the API server by name. The last two are
deliberate denials: each is expected to fail.

```bash
probe deploy/prom http://sim-a:8000/metrics
probe k6-probe http://sim-a:8000/metrics
probe other http://sim-a:8000/metrics
probe k6-probe http://kubernetes.default.svc.cluster.local.:443/
```

<!-- gate: output -->
```
deploy/prom -> http://sim-a:8000/metrics: # HELP process_cpu_seconds_total Total user and system CPU time spent  (0 s)
k6-probe -> http://sim-a:8000/metrics: # HELP process_cpu_seconds_total Total user and system CPU time spent  (0 s)
other -> http://sim-a:8000/metrics: wget: download timed out (4 s)
k6-probe -> http://kubernetes.default.svc.cluster.local.:443/: wget: download timed out (3 s)
```

Prometheus and the Pod labelled `app=k6` get the metrics page. `other` gets a
timeout, which is how a dropped packet looks: nothing answers, and `wget`
gives up after its 3 seconds. The `(4 s)` is the clock difference in whole
seconds, rounded, and it includes the `exec` overhead. Two policies stop it,
the default deny on its egress and the missing ingress allow on the engine,
and the test does not say which one dropped the packet. The last request shows
that a client with k6's label cannot reach the API server either. The default
deny blocks it, and the `clients-to-engines` egress rule names only Pods
labelled `app=sim`. The request resolves the name, because `allow-dns` lets
the Pod reach DNS, and then the connection times out. This lab does not repeat
that request with the policy removed, so the timeout shows that the request is
dropped, not what a reachable API server would have answered.

The lab turns each line into a check, and then removes the probe Pods so that
the footprint in step 12 counts only the engines and Prometheus:

<!-- gate: output -->
```
check: Prometheus reaches the engine: ok
check: a Pod labelled app=k6 reaches the engine: ok
check: a Pod with no allow rule cannot reach the engine: ok
check: a Pod labelled app=k6 cannot reach anything but the engines: ok
```

### Part 2: a closed-model sweep, the queue and the knee

The load script, `load.js`, is shown here in full. It reads its settings from
environment variables. The `closed` scenario runs a fixed number of virtual
users, `VUS`, and each user sends its next request only after the last reply
arrives. The `handleSummary` function prints the `LOAD` line that the sweep
reads back.

A closed model fits this sweep because each user waits for its own reply. The
number of requests in flight is then the number of users, and that is the
variable the sweep changes.
[06.06](../06-production-readiness/06-capacity-and-cost.md) covers open and
closed models and coordinated omission.

The prompts start with a unique token, so each one misses the prefix cache.
The script's comment says that a unique first token changes every block hash
after it. The token is the run's name plus the user and iteration numbers,
for example `sw4u1x0`, so a later run does not repeat a prompt that an
earlier run sent, and find its blocks still in the cache.

```javascript
import http from 'k6/http';

const target = __ENV.TARGET;
const mode = __ENV.MODE;
const secs = parseInt(__ENV.DURATION || '20', 10);
const tail = Array.from({ length: parseInt(__ENV.WORDS || '40', 10) }, (_, i) => 'term' + i).join(' ');
const longA = Array.from({ length: 200 }, (_, i) => 'alpha' + i).join(' ');
const longB = Array.from({ length: 200 }, (_, i) => 'bravo' + i).join(' ');
const params = { headers: { 'Content-Type': 'application/json' } };

function ask(prompt) {
  const body = JSON.stringify({ model: 'chat-sim', max_tokens: 24, min_tokens: 24,
    messages: [{ role: 'user', content: prompt }] });
  return http.post(`http://${target}:8000/v1/chat/completions`, body, params);
}

const scenarios = {};
if (mode === 'closed') {
  scenarios.closed = { executor: 'constant-vus', vus: parseInt(__ENV.VUS, 10), duration: `${secs}s`, exec: 'closed' };
}
if (mode === 'prefix') {
  scenarios.prefix = { executor: 'per-vu-iterations', vus: 1, iterations: 6, exec: 'prefix' };
}
const thresholds = { http_req_failed: ['rate<0.01'] };
if (__ENV.GATE_P95) thresholds.http_req_duration = [`p(95)<${__ENV.GATE_P95}`];
if (__ENV.GATE_RPS) thresholds.iterations = [`rate>=${__ENV.GATE_RPS}`];

export const options = { scenarios, thresholds, summaryTrendStats: ['avg', 'med', 'p(95)', 'p(99)', 'max'] };

// A unique first token changes every block hash after it, so these prompts miss the prefix cache.
// The run name is part of it, so a later run does not reuse an earlier run's blocks.
export function closed() { ask(`${__ENV.RUN}u${__VU}x${__ITER} ${tail}`); }
export function prefix() {
  const res = ask(__ITER < 5 ? longA : longB);
  console.log(`PREFIX n=${__ITER + 1} prompt=${__ITER < 5 ? 'A' : 'B'} ms=${res.timings.duration.toFixed(0)}`);
}

export function handleSummary(data) {
  if (mode !== 'closed') return {};
  const v = data.metrics.http_req_duration.values;
  const it = data.metrics.iterations.values;
  const failed = data.metrics.http_req_failed.values.passes;
  return { stdout: `LOAD vus=${__ENV.VUS} thr_per_s=${it.rate.toFixed(2)} requests=${it.count}` +
    ` avg_ms=${v.avg.toFixed(0)} p50_ms=${v.med.toFixed(0)} p95_ms=${v['p(95)'].toFixed(0)}` +
    ` p99_ms=${v['p(99)'].toFixed(0)} max_ms=${v.max.toFixed(0)} failed=${failed}\n` };
}
```

**Step 4.** The sweep runs 1, 2, 4, 8 and 16 users against sim-a, whose
`--max-num-seqs` is 4. The loop calls the lab's `sweep_point` helper once for
each user count. The helper starts a k6 Job for 20 seconds, waits 11 seconds,
and then reads the engine's gauges from Prometheus as 8 second averages (the
cache as an 8 second maximum). After the Job ends it reads the engine's own
histograms over the length of the run. These are the queries, with `sim-a` as
the job label and `N` as the run length in seconds:

```promql
avg_over_time(vllm:num_requests_running{job="sim-a"}[8s])
avg_over_time(vllm:num_requests_waiting{job="sim-a"}[8s])
max_over_time(vllm:kv_cache_usage_perc{job="sim-a"}[8s])
histogram_quantile(0.95, sum by (le) (increase(vllm:time_to_first_token_seconds_bucket{job="sim-a"}[Ns])))
increase(vllm:e2e_request_latency_seconds_sum{job="sim-a"}[Ns]) / increase(vllm:e2e_request_latency_seconds_count{job="sim-a"}[Ns])
increase(vllm:generation_tokens_total{job="sim-a"}[Ns]) / N
```

```bash
for c in 1 2 4 8 16; do sweep_point $c sim-a "sw$c"; done
```

<!-- gate: output -->
```
c=1: LOAD vus=1 thr_per_s=1.42 requests=29 avg_ms=706 p50_ms=706 p95_ms=708 p99_ms=709 max_ms=709 failed=0
c=2: LOAD vus=2 thr_per_s=2.42 requests=50 avg_ms=827 p50_ms=827 p95_ms=831 p99_ms=831 max_ms=832 failed=0
c=4: LOAD vus=4 thr_per_s=3.77 requests=76 avg_ms=1060 p50_ms=1062 p95_ms=1065 p99_ms=1067 max_ms=1068 failed=0
c=8: LOAD vus=8 thr_per_s=3.77 requests=80 avg_ms=2064 p50_ms=2120 p95_ms=2125 p99_ms=2125 max_ms=2126 failed=0
c=16: LOAD vus=16 thr_per_s=3.77 requests=88 avg_ms=3949 p50_ms=4244 p95_ms=4250 p99_ms=4252 max_ms=4255 failed=0
```

Throughput stops rising at four users. From four to sixteen users it stays
at 3.77 requests per second, while p95 latency rises from 1065 ms to 4250 ms.

**Step 5.** The awk program joins the sweep file into one table: throughput,
average and p95 latency, the engine's running and waiting counts, KV cache
usage, and TTFT p95 from the engine. The checks print after the table.

```bash
awk -F'\t' 'BEGIN{printf "%4s %9s %8s %8s %8s %8s %7s %12s %11s\n","vus","thr/s","avg_ms","p95_ms","running","waiting","kv","ttft_p95_ms","tokens/s"}
  {printf "%4d %9.2f %8d %8d %8.2f %8.2f %7.3f %12.0f %11.1f\n",$1,$2,$3,$4,$5,$6,$7,$8*1000,$10}' sweep.tsv
```

<!-- gate: output -->
```
 vus     thr/s   avg_ms   p95_ms  running  waiting      kv  ttft_p95_ms    tokens/s
   1      1.42      706      708     1.00     0.00   0.031          242        28.3
   2      2.42      827      831     2.00     0.00   0.062          242        52.2
   4      3.77     1060     1065     4.00     0.00   0.125          242        79.3
   8      3.77     2064     2125     4.00     4.00   0.125         2421        76.8
  16      3.77     3949     4250     4.00    12.00   0.125         4855        78.2

check: no queue at or below max-num-seqs: ok
check: a queue of several requests at 8 and 16 users: ok
check: running requests stop at max-num-seqs: ok
```

Up to four users nothing waits. At eight users four requests wait, and at
sixteen users twelve wait. KV cache usage reaches 0.125 at four users and
stays there. TTFT p95 is 242 ms up to four users, then 2421 ms at eight and
4855 ms at sixteen.

**Step 5b.** Four users again, this time with 200-word prompts instead of
40-word prompts. The first echo line prints the 40-word result from step 5 for
comparison.

```bash
WORDS=200 sweep_point 4 sim-a long long.tsv; unset WORDS
echo "4 users, 40-word prompts (step 5):  $(awk -F'\t' '$1==4 {printf "kv_cache_usage_perc %.3f, TTFT p95 %.0f ms, %.2f requests per second", $7, $8*1000, $2}' sweep.tsv)"
echo "4 users, 200-word prompts:           $(awk -F'\t' '{printf "kv_cache_usage_perc %.3f, TTFT p95 %.0f ms, %.2f requests per second", $7, $8*1000, $2}' long.tsv)"
```

<!-- gate: output -->
```
c=4: LOAD vus=4 thr_per_s=2.57 requests=55 avg_ms=1528 p50_ms=1541 p95_ms=1544 p99_ms=1545 max_ms=1546 failed=0
4 users, 40-word prompts (step 5):  kv_cache_usage_perc 0.125, TTFT p95 242 ms, 3.77 requests per second
4 users, 200-word prompts:           kv_cache_usage_perc 0.750, TTFT p95 738 ms, 2.57 requests per second

check: longer prompts hold more of the KV cache: ok
```

KV cache usage goes from 0.125 to 0.750, and TTFT p95 goes from 242 ms to 738
ms. Throughput falls from 3.77 to 2.57 requests per second. Longer prompts
hold more of the cache, and the first token of each reply takes longer.

**Step 6.** The knee is the smallest user count whose doubling adds less than
10% throughput. The floor is the p95 at one user. The awk program also prints
Little's law as a check. Little's law says that the number of requests in the
system equals throughput times the average time each one spends there, which
[06.06](../06-production-readiness/06-capacity-and-cost.md) explains. Here the
k6 average latency and the engine's counts are both compared with the user
count.

```bash
awk -F'\t' '{thr[$1]=$2; avg[$1]=$3; p95[$1]=$4; run[$1]=$5; wait[$1]=$6; e2e[$1]=$9}
  END{
    knee=""; n=split("1 2 4 8",cs," ");
    for(i=1;i<=n;i++){c=cs[i]; if(thr[2*c] < 1.10*thr[c]){knee=c; break}}
    printf "knee: the smallest concurrency whose doubling adds under 10%% throughput: %s\n", knee
    printf "floor: p95 %d ms at 1 user; at the knee p95 is %d ms (%.1f times the floor)\n", p95[1], p95[knee], p95[knee]/p95[1]
    for(i=1;i<=5;i++){c=(i==1?1:(i==2?2:(i==3?4:(i==4?8:16))));
      printf "Little: vus=%2d  thr x avg latency (k6) = %5.2f   running+waiting (engine) = %5.2f   thr x e2e (engine) = %5.2f\n", c, thr[c]*avg[c]/1000, run[c]+wait[c], thr[c]*e2e[c]}
  }' sweep.tsv
```

<!-- gate: output -->
```
knee: the smallest concurrency whose doubling adds under 10% throughput: 4
floor: p95 708 ms at 1 user; at the knee p95 is 1065 ms (1.5 times the floor)
Little: vus= 1  thr x avg latency (k6) =  1.00   running+waiting (engine) =  1.00   thr x e2e (engine) =  1.00
Little: vus= 2  thr x avg latency (k6) =  2.00   running+waiting (engine) =  2.00   thr x e2e (engine) =  2.00
Little: vus= 4  thr x avg latency (k6) =  4.00   running+waiting (engine) =  4.00   thr x e2e (engine) =  4.00
Little: vus= 8  thr x avg latency (k6) =  7.78   running+waiting (engine) =  8.00   thr x e2e (engine) =  7.78
Little: vus=16  thr x avg latency (k6) = 14.89   running+waiting (engine) = 16.00   thr x e2e (engine) = 14.89

check: the knee is at max-num-seqs (4): ok
check: Little's law holds on the k6 numbers within 10 percent: ok
check: Little's law holds on the engine's numbers within 15 percent: ok
```

The knee is at 4 users, the same as `--max-num-seqs`. The p95 there is 1065
ms, which is 1.5 times the floor of 708 ms. That 1.5 is the configured
`--time-factor-under-load=1.5`: the simulator multiplies time by 1.5 when
`max-num-seqs` requests run, and 708 x 1.5 = 1062 is close to 1065. So the
ratio is a property of the simulator, not a result about engines. The flat
throughput past 4 users is built in as well, and a real engine often keeps
gaining throughput as the batch grows toward its limit before it plateaus.
Read the method from this table: find where throughput stops rising and
latency leaves its floor. Do not read the ratio. Little's law holds on the k6
numbers and on the engine's numbers. Each check prints ok in the transcript:
within 10 percent on the k6 numbers and within 15 percent on the engine's.
A sweep that fails this check has a measurement problem, such as a harness
limit or a dropped request. It is not a finding about the engine.

This knee rule is not the one [06.06][ch0606] uses, and the two answer
different questions. Here the controlled variable is concurrency, the engine
is slot-limited, and the rule looks for the throughput plateau. 06.06 finds
the knee on an open-rate sweep: the first rate whose p95 is above three times
the p95 at the lowest rate. Its remark that a closed run cannot find the knee
is about one fixed-N run, which measures latency at the arrival rate that N
happens to produce and not at a rate you chose. The two rules also disagree on
this table. 3 x 708 = 2124 ms, and the p95 at 8 users is 2125 ms, so 06.06's
p95 rule, applied by analogy, gives 8 users and not 4. Use this rule to find
how many concurrent requests one engine can usefully hold. When you size
replicas by request rate, use 06.06's open sweep and its rule.

### Part 3: the engine's own metrics under load, and the prefix cache

The earlier steps measured the load from the client side, with k6. This
part reads the engine's own `/metrics` while the load runs. The client sees
how long each request took. The engine shows where that time went: the
slots, the queue, the KV cache and the prefix cache.

The engine here has four slots, set with `max-num-seqs` 4. It is
`llm-d-inference-sim` v1.1.0, which serves the metric names that vLLM
v0.35.0 serves, and its latencies are configured, not measured. Read the
numbers in this part as the shape of the method. The method carries over to a
real server. The numbers do not.

Step 7 starts 12 virtual users, then reads the engine 9 s in, so the queue
has had time to fill:

```bash
k6start raw closed 12 20s sim-a
sleep 9
engine sim-a /metrics | grep -E '^vllm:(num_requests_running|num_requests_waiting|kv_cache_usage_perc|prefix_cache_hits_total|prefix_cache_queries_total)\{'
k6finish raw
grep '^LOAD' raw.log
```

<!-- gate: output -->
```
vllm:kv_cache_usage_perc{model_name="chat-sim"} 0.125
vllm:num_requests_running{model_name="chat-sim"} 4
vllm:num_requests_waiting{model_name="chat-sim"} 8
vllm:prefix_cache_hits_total{model_name="chat-sim"} 0
vllm:prefix_cache_queries_total{model_name="chat-sim"} 27856
LOAD vus=12 thr_per_s=3.77 requests=84 avg_ms=3026 p50_ms=3180 p95_ms=3189 p99_ms=3190 max_ms=3190 failed=0
```

The counters are cumulative since the engine started, and they read 0 hits
here because every prompt of every run so far was unique. The 12 users fill
the four slots, so `vllm:num_requests_running` is 4.
The other eight wait, so `vllm:num_requests_waiting` is 8. The KV cache is
0.125 full. `vllm:kv_cache_usage_perc` is a fraction from 0 to 1, not a
percentage, and the [vLLM metrics design][vmetrics] document describes it
that way.

The run finished at 3.77 requests per second. The 4-user run in Part 2
finished at 3.77 too. Eight extra users bought a longer queue and no more
throughput. The limit here is the slots, so every user past four waits.
The queue is where the extra users go, and the client's latency numbers
grow with it. [Little's law][l06] explains why the two numbers move
together.

Two names to keep straight when you build a dashboard, both covered in the
metrics section. `vllm:num_requests_waiting_by_reason` splits the queue in
vLLM v0.35.0, and the simulator does not serve it, so a panel on it shows no
data against the lab engine. `gpu_cache_usage_perc` is the older name of the
KV cache gauge, and a query on it returns no series. The project's own
dashboard fix ([PR 27133][pr27133]) treats the old name as outdated.
Check the names against the live `/metrics` before you write a rule, as step
3 did.

**The prefix cache.** The mental model section described it: vLLM hashes
each KV block from its own tokens and the prefix before it, so two requests
that start with the same text can share the blocks for that text
([design][prefix]). In v0.35.0 the engine turns it on for ordinary generative
models, as the knobs section says. The simulator follows the same idea. A cache
hit is not prefilled, and with a prefill time per token set, a hit lowers the
simulated time to first token ([kv-cache docs][simkv]).

Step 8 sends the same 200-word prompt five times, then a different prompt.
It reads the two counters before the run and after it:

```bash
H0=$(engine sim-a /metrics | sed -n 's/^vllm:prefix_cache_hits_total{[^}]*} //p')
Q0=$(engine sim-a /metrics | sed -n 's/^vllm:prefix_cache_queries_total{[^}]*} //p')
k6start prefix prefix 1 20s sim-a
k6finish prefix
sed -n 's/.*msg="\(PREFIX [^"]*\)".*/\1/p' prefix.log
H1=$(engine sim-a /metrics | sed -n 's/^vllm:prefix_cache_hits_total{[^}]*} //p')
Q1=$(engine sim-a /metrics | sed -n 's/^vllm:prefix_cache_queries_total{[^}]*} //p')
echo "prefix cache over the run: hits +$((H1 - H0)) tokens of +$((Q1 - Q0)) queried"
```

<!-- gate: output -->
```
PREFIX n=1 prompt=A ms=1024
PREFIX n=2 prompt=A ms=639
PREFIX n=3 prompt=A ms=641
PREFIX n=4 prompt=A ms=642
PREFIX n=5 prompt=A ms=641
PREFIX n=6 prompt=B ms=1025
prefix cache over the run: hits +768 tokens of +1230 queried
```

The first request takes 1024 ms. The four repeats take 639 to 642 ms, about
385 ms less. That is the prefill the cache skips: the run queried 1,230 prompt
tokens over six requests, about 205 per prompt, and the simulator charges 2 ms
per uncached token. The sixth request, with a new prompt, takes 1025 ms
again, so the cache does not help a prompt it has not seen. The check lines
in the lab's output say the same thing:

<!-- gate: output -->
```
check: the repeats are faster than the first request: ok
check: a new prompt misses again: ok
```

The counters moved by 768 tokens of 1,230 queried. They count tokens, not
requests, so read the hit count as a share of tokens. The prefix hit ratio
in step 11 is a rate over these same two counters.

This matters for benchmarks. A load that repeats one prompt measures the
cache, not the engine. The latency it reports is the latency the cache
earned. Step 11 reads the prefix hit ratio 40 s into the overload and gets
0, because the prompts in that load are unique. If a load test sends one
prompt from every user, turn the cache off for the test with
`--no-enable-prefix-caching`, or make every prompt different, and say which
one you did.

### Part 4: a baseline gate for CI

A gate turns a measurement into a pass or a fail. The baseline is the set
of numbers from a run you trust, kept next to the code. Step 9 takes the
baseline from the 4-user row of the sweep, the knee, and writes it to
`baseline.json`:

```bash
cat baseline.json
```

<!-- gate: output -->
```
{
  "users": 4,
  "p95_ms": 1065,
  "throughput_per_s": 3.77
}
```

The gate reruns the same closed model at 4 users for 20 s. It holds the run
to two bounds, and each bound is a k6 threshold:

- The p95 of `http_req_duration` must be under 1.25 times the baseline p95.
  That is 1.25 x 1065 = 1331.25, which the gate states as 1331 ms.
- The rate of `iterations` must be at least 0.8 times the baseline
  throughput. That is 0.8 x 3.77 = 3.016, which the gate states as 3.02 per
  second.

A k6 threshold is a pass or fail rule on a metric. The
[threshold docs][k6thr] show the syntax, for example the short form
`http_req_duration: ['p(95)<200']`. When any threshold fails, k6 exits with
code 99. The [k6 exit codes][k6codes] name that value
`ThresholdsHaveFailed`. The CI step needs no special logic. It fails on any
non-zero exit, and that includes 99.

The gate passes on the baseline configuration. This run should pass, and it
does. `GP95` and `GRPS` hold the two bounds, and the helpers pass them to k6 as
`GATE_P95` and `GATE_RPS`, which `load.js` turns into thresholds:

```bash
echo "gate: p(95) < $GP95 ms and iterations rate >= $GRPS per second, at 4 users for 20 s"
k6start gatea closed 4 20s sim-a "$GP95" "$GRPS"
k6finish gatea
grep '^LOAD' gatea.log
echo "gate on sim-a (the baseline configuration): k6 exit code $EXIT"
```

<!-- gate: output -->
```
gate: p(95) < 1331 ms and iterations rate >= 3.02 per second, at 4 users for 20 s
LOAD vus=4 thr_per_s=3.77 requests=76 avg_ms=1059 p50_ms=1061 p95_ms=1064 p99_ms=1065 max_ms=1065 failed=0
gate on sim-a (the baseline configuration): k6 exit code 0
```

The p95 is 1064 ms and the throughput is 3.77 per second. Both sit inside
the bounds, so k6 exits 0.

The next run is a deliberate failure. `sim-b` decodes at 45 ms per token,
where `sim-a` decodes at 25 ms per token. The same gate on it must fail.
The lab labels the step as deliberate, and it is. Nothing here is a bug to
fix:

```bash
echo "deliberate: sim-b decodes at 45 ms per token instead of 25 ms; the same gate on it must fail"
k6start gateb closed 4 20s sim-b "$GP95" "$GRPS"
k6finish gateb
grep '^LOAD' gateb.log
grep -o 'thresholds on metrics.*' gateb.log
echo "gate on sim-b (the slower configuration): k6 exit code $EXIT"
```

<!-- gate: output -->
```
deliberate: sim-b decodes at 45 ms per token instead of 25 ms; the same gate on it must fail
LOAD vus=4 thr_per_s=2.28 requests=48 avg_ms=1750 p50_ms=1752 p95_ms=1756 p99_ms=1756 max_ms=1757 failed=0
thresholds on metrics 'http_req_duration, iterations' have been crossed"
gate on sim-b (the slower configuration): k6 exit code 99
```

The throughput fell to 2.28 per second and the p95 rose to 1756 ms. Both
thresholds are crossed, and k6 names the two metrics in its message. The
trailing quote in that message is in the captured output. The lab checks
both halves of the step:

<!-- gate: output -->
```
check: the gate passes on the baseline configuration: ok
check: the gate fails on the slower configuration with k6's threshold exit code 99: ok
```

Two habits follow from this. First, a gate that never fails is not a gate.
Keep a run like the sim-b one in your test set, so you know the gate can
go red. Second, when the engine changes on purpose, rerun the baseline and
commit the new `baseline.json` in a change of its own, with the reason in
the message. Do not loosen a threshold to turn a red job green. A threshold
is a statement of what the service must do, so changing it needs the same
review as any change to a control.

These numbers come from the simulator. The gate proves that the method
catches a slower engine. It does not say what a real model would do on a
real GPU.

### Part 5: a burn-rate alert on time to first token

Parts 3 and 4 look at one run at a time. An alert looks at a window of time
and says whether the service is spending its error budget too fast. The
lab's Prometheus loads a rule group named `llm-alerts`. Before the load
starts, the page alert `LLMTTFTBudgetBurnPage` is inactive:

```bash
kubectl -n "$NS" exec deploy/prom -- wget -qO- http://localhost:9090/api/v1/rules | jq -r '.data.groups[] | select(.name=="llm-alerts") | .rules[] | "\(.name) state=\(.state) health=\(.health)"'
```

<!-- gate: output -->
```
LLMTTFTBudgetBurnPage state=inactive health=ok
```

The method, a 14.4 burn rate on a one-hour window of a 30-day budget with a
second, shorter window, is in [06.07][l07]. This step does not restate it.
It shows the alert working on the lab engine. The rules are the file shown in
the metrics section, with windows of 1 minute and 5 seconds so that a lab of
minutes can fire and clear it.

Step 10 sends 16 users for 80 s, then stops the load. Every 10 s it reads
two ratios: the share of first tokens later than 0.5 s over the last 1 m,
and the same share over the last 5 s. It also reads the p95 over 30 s for
reference, and it notes when the alert is firing. Each row is four instant
queries against Prometheus:

```promql
llm:ttft_bad:ratio_rate1m{job="sim-a"}
llm:ttft_bad:ratio_rate5s{job="sim-a"}
llm:ttft:p95_30s{job="sim-a"}
count(ALERTS{alertname="LLMTTFTBudgetBurnPage",alertstate="firing"})
```

<!-- gate: output -->
```
t= 10s load=running ttft_bad_1m=0.30  ttft_bad_5s=1.00  ttft_p95_30s=4.82   alert=no
t= 21s load=running ttft_bad_1m=0.69  ttft_bad_5s=1.00  ttft_p95_30s=4.85   alert=firing
t= 33s load=running ttft_bad_1m=0.97  ttft_bad_5s=1.00  ttft_p95_30s=4.88   alert=firing
t= 44s load=running ttft_bad_1m=0.98  ttft_bad_5s=1.00  ttft_p95_30s=4.88   alert=firing
t= 56s load=running ttft_bad_1m=0.98  ttft_bad_5s=1.00  ttft_p95_30s=4.88   alert=firing
t= 67s load=running ttft_bad_1m=1.00  ttft_bad_5s=1.00  ttft_p95_30s=4.88   alert=firing
t= 79s load=running ttft_bad_1m=1.00  ttft_bad_5s=1.00  ttft_p95_30s=4.88   alert=firing
t= 90s load=ended   ttft_bad_1m=1.00  ttft_bad_5s=NaN   ttft_p95_30s=4.88   alert=no
t=101s load=ended   ttft_bad_1m=1.00  ttft_bad_5s=NaN   ttft_p95_30s=4.88   alert=no
t=122s load=ended   ttft_bad_1m=1.00  ttft_bad_5s=NaN   ttft_p95_30s=NaN    alert=no
t=133s load=ended   ttft_bad_1m=1.00  ttft_bad_5s=NaN   ttft_p95_30s=NaN    alert=no
t=144s load=ended   ttft_bad_1m=NaN   ttft_bad_5s=NaN   ttft_p95_30s=NaN    alert=no
alert first firing at t=21s, gone at t=90s; the 80 s of load had ended by t=90s
```

Read the 1 m column first. It climbs as the slow requests fill the window:
0.30 at 10 s, 0.69 at 21 s, 0.97 at 33 s, and 1.00 from 67 s on. The 5 s
column is 1.00 from the first sample. Under this load, every first token in
that short window is late.

The alert first fires at t=21 s. The 1 m ratio in that row is 0.69, under
the 0.72 threshold, which looks wrong. The four queries of a row run one after
another, so a row is not one instant, and the ratio was still climbing. The
transcript does not keep the rule's evaluation history, so this chapter
claims no more than that. When you debug a page, read the alert state and the
ratios at the same moment. The alert stays firing while the
load runs. At t=90 s the load has ended. The 5 s ratio reads NaN. No first
token arrived in the last 5 s, so both rates in the ratio are 0, and 0 over 0
is NaN. A NaN is not above 0.72, so the second condition is false and the
alert clears. The 1 m ratio still reads 1.00 at that point, so the short
window is what clears the alert. That is the job of the second window in the
method [06.07][l07] describes. A long window alone would keep the page open
for as long as the slow requests stayed in it, after the burn had stopped.

The same mechanism makes the alert blind in one case. TTFT is observed only
when a first token is emitted. If an engine wedges, or every request hangs
before its first token, no observations arrive. Both rates are 0, the ratio is
NaN, and the alert is false exactly when users are worst off. It also cannot
see requests that are still queued and have not yet received a token. So this
alert covers slow first tokens on a live engine, and nothing else. Pair it
with a second rule that fires on `vllm:num_requests_waiting > 0` while
`rate(vllm:generation_tokens_total[1m]) == 0`, and with an `up == 0` or
`absent()` rule. This chapter does not show or run that rule.

The idle engine did not fire. The lab checks both halves of the alert:

<!-- gate: output -->
```
check: the burn-rate alert fired under overload: ok
check: the alert cleared after the load ended: ok
check: the alert did not fire for the idle engine: ok
```

Step 11 reads the other service-level indicators in the same rule set, 40 s
into the overload. Step 10 saved them to `sli.txt`, and each line is one
recording rule:

```bash
cat sli.txt
```

<!-- gate: output -->
```
llm:itl:mean_30s{job="sim-a"} = 0.03749834721660342
llm:tokens_per_second:rate30s{job="sim-a"} = 89.37931034482759
llm:prefix_cache_hit:ratio_rate30s{job="sim-a"} = 0
```

The mean inter-token latency is 0.0375 s, which is 37.5 ms. That is the
25 ms per token of `sim-a` times a load factor of 1.5 that the lab applies
under load. The simulator's time factor under load is documented in the
[configuration docs][s4r5]. The engine emits 89.4 tokens per second. The
prefix hit ratio is 0, for the unique prompts described in Part 3.

### The footprint

Step 12 reads the cost of the lab with the engines and Prometheus still
running. The namespace holds three Pods that run at the same time:

```bash
kubectl -n "$NS" get pods --field-selector=status.phase=Running -o custom-columns=NAME:.metadata.name,CPU_REQ:.spec.containers[0].resources.requests.cpu,MEM_REQ:.spec.containers[0].resources.requests.memory,MEM_LIMIT:.spec.containers[0].resources.limits.memory
```

<!-- gate: output -->
```
NAME                     CPU_REQ   MEM_REQ   MEM_LIMIT
prom-575489447d-8sm4d    100m      128Mi     256Mi
sim-a-8546dbc96f-xjphb   100m      64Mi      128Mi
sim-b-5b8ddc46b8-55wxc   100m      64Mi      128Mi
```

Each simulator asks for 100m of CPU and 64Mi of memory, with a 128Mi limit.
Prometheus asks for 100m and 128Mi, with a 256Mi limit. The table lists only
Pods in the Running phase, so a k6 Job that has finished is not in it.

The node is one kind container. The lab takes three memory samples into the
16-user run of step 10, at 20, 40 and 60 s, while k6, both engines and
Prometheus are up:

<!-- gate: output -->
```
node container memory at 20, 40 and 60 s into the 16-user run (k6, both engines and Prometheus up): 1.059GiB / 7.134GiB 1.063GiB / 7.134GiB 1.092GiB / 7.134GiB 
```

The samples are 1.059, 1.063 and 1.092 GiB. A single `docker stats` read at
the end of the step comes after the load has ended and k6 is gone, and it
reads lower:

<!-- gate: output -->
```
NAME                      CPU %     MEM USAGE / LIMIT
lab-12-13-control-plane   16.61%    742.1MiB / 7.134GiB
```

The node container uses 742.1 MiB, against the 7.134 GiB that `docker stats`
reports as its limit. The step also reads `/proc/pressure/memory`, the
kernel's memory pressure file. That file exists only on a Linux host with
pressure stall information, and the lines below come from the lab host. On
another host the script prints `no PSI on this host` instead. Memory
pressure stayed low through the run:

<!-- gate: output -->
```
some avg10=0.19 avg60=0.22 avg300=0.08 total=1490801393
full avg10=0.19 avg60=0.15 avg300=0.05 total=1038327639
```

The whole lab, the load generator included, stayed under 1.1 GiB of node
memory in this run. That is the figure to compare against when you rerun the
lab on other hardware. This footprint does not tell you what a real vLLM
server would need. That server loads a model, and the model sets the cost.

### Cleanup

Step 13 deletes the lab namespace and then checks that it is gone:

```bash
kubectl delete ns "$NS" --wait=true --timeout=180s
kubectl get ns "$NS" 2>&1 | head -2
```

<!-- gate: output -->
```
namespace "p12-13-infer" deleted
Error from server (NotFound): namespaces "p12-13-infer" not found
```

The second line is the proof. The namespace is gone, so a `get` returns
`NotFound`. The delete waits for the namespace to finish terminating, up to
180 s, so the check does not race it.

The lab script also deletes the namespace from a trap. That means the
cleanup runs on any exit, including a failed check, so a broken run does
not leave engines or Prometheus behind on the node. The lab ends with its
own count of failed checks:

<!-- gate: output -->
```
checks failed: 0
```

The steps above come from the [lab script][lab], which runs them in order.

### Part 6: real vLLM on CPU, on a runner

Runner, not reproducible on a small host. Every output block in this part was
captured on a GitHub Actions runner, in [run 49009895839][s4r1], through the
local harness that mirrors `lab-on-runner.yml`. The host is Ubuntu 26.04.1 LTS
with 4 vCPU and about 16 GiB of memory. It ran Kubernetes v1.37.0 in one kind
node (kind v0.33.0, kubectl v1.37.2, Helm v3.22.1, containerd 2.3.4), and the
script exited 0. The recording is the second half of
[`evidence/12-13.txt`](../examples/security-lab/evidence/12-13.txt). The steps
of this part are the runner script's own, 1 to 10, and are numbered apart from
the 13 steps of the main part.

The earlier parts ran the simulator. This part runs the real engine: vLLM
v0.35.0 on CPU, serving a 135M-parameter model. The metric names, the queue
and the KV cache are vLLM's own, so the same queries apply. The numbers are
CPU numbers from one runner. They show the method. They are not a GPU
benchmark and they are not a capacity plan.

**Why a runner.** The vLLM server requests 2 CPU and 3Gi of memory, with a 6Gi
limit, and the lab needs about 6 GiB of free disk. A small host does not meet
those numbers. [12.09](09-securing-llm-serving-and-model-supply-chain.md)
explains the same constraint, and this part uses the same vLLM image pin, the
CPU image `vllm/vllm-openai-cpu` at v0.35.0, pinned by digest.

**Which manifests are shown.** The Deployment, which carries the one field a
reader must not leave out, is shown in full below. The namespace, the loader
Pod, Prometheus and the k6 Job are script-only. They are in
[`labs/12-13-vllm.sh`](../examples/security-lab/labs/12-13-vllm.sh), they have
the same baseline as the simulator's manifests, and this part shows their
output.

The model is SmolLM2-135M-Instruct at commit
`12fd25f77366fa6b3b4b768ec3050bf629380bac`. Its
[config.json](https://huggingface.co/HuggingFaceTB/SmolLM2-135M-Instruct/raw/12fd25f77366fa6b3b4b768ec3050bf629380bac/config.json)
has 30 layers, 9 attention heads, 3 KV heads and a hidden size of 576.

**Runner step 1.** The namespace is `restricted`, with four NetworkPolicies: a
default deny and three explicit allows.

```bash
kubectl apply -f namespace.yaml
kubectl get ns "$NS" -L pod-security.kubernetes.io/enforce
```

Runner, not reproducible on a small host (runner step 1):

<!-- gate: output -->
```
namespace/p12-13-vllm created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-dns created
networkpolicy.networking.k8s.io/clients-to-vllm created
networkpolicy.networking.k8s.io/vllm-from-clients created
NAME          STATUS   AGE   ENFORCE
p12-13-vllm   Active   0s    restricted
```

**Runner step 2.** The script downloads the model at the pinned commit and
checks every file against a SHA-256 it holds. A file that does not match
fails the check.

```bash
for f in $(awk '{print $2}' model.sha256); do curl -fsSL --retry 3 -o model/$f "https://huggingface.co/$REPO/resolve/$REV/$f" || echo "download failed: $f"; done; (cd model && sha256sum -c ../model.sha256)
du -sh model | cut -f1
```

Runner, not reproducible on a small host (runner step 2):

<!-- gate: output -->
```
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

**Runner step 3.** A loader Pod copies the model onto a PVC, and is then
removed. The volume stays for the server.

```bash
envsubst '$PY_IMAGE' <loader.yaml | kubectl apply -f - | grep -E 'pod|persistentvolumeclaim'
kubectl -n "$NS" wait --for=condition=Ready pod/loader --timeout=300s
kubectl -n "$NS" exec loader -- mkdir -p /models/smollm2 && tar -C model -cf - . | kubectl -n "$NS" exec -i loader -- tar -xf - -C /models/smollm2 --no-same-owner
kubectl -n "$NS" exec loader -- du -sh /models/smollm2
kubectl -n "$NS" delete pod loader --wait=true >/dev/null && echo "loader removed; the volume stays"
```

Runner, not reproducible on a small host (runner step 3):

<!-- gate: output -->
```
persistentvolumeclaim/models created
pod/loader created
pod/loader condition met
260M    /models/smollm2
loader removed; the volume stays
```

**Runner step 4.** vLLM starts next to a Prometheus that reads its metrics. The
server runs with `--max-num-seqs 4`, the limit that runner step 6 sweeps
against, and `--max-model-len 512`. It requests 2 CPU and 3Gi with a 6Gi
limit, as runner step 9 shows. The manifest carries the baseline, and two
fields are worth reading before the output. `VLLM_NO_USAGE_STATS` and
`DO_NOT_TRACK` turn off vLLM's usage statistics, as
[12.09](09-securing-llm-serving-and-model-supply-chain.md) explains.
`enableServiceLinks: false` is explained after the output, because the first
two runs failed without it.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: vllm, namespace: p12-13-vllm}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: vllm, namespace: p12-13-vllm}
spec:
  replicas: 1
  strategy: {type: Recreate}
  progressDeadlineSeconds: 1800
  selector: {matchLabels: {app: vllm}}
  template:
    metadata: {labels: {app: vllm}}
    spec:
      serviceAccountName: vllm
      automountServiceAccountToken: false
      # A Service named vllm makes the kubelet inject VLLM_PORT=tcp://..., which vLLM
      # refuses as a URI (envs.py, get_vllm_port). Service links are off for that.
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
          args: ["/models/smollm2", "--served-model-name", "smollm2", "--host", "0.0.0.0", "--port", "8000", "--dtype", "float32", "--max-model-len", "512", "--max-num-seqs", "4"]
          env:
            - {name: HF_HUB_OFFLINE, value: "1"}
            - {name: VLLM_NO_USAGE_STATS, value: "1"}
            - {name: DO_NOT_TRACK, value: "1"}
            - {name: HOME, value: /tmp}
            - {name: XDG_CACHE_HOME, value: /tmp/.cache}
            - {name: XDG_CONFIG_HOME, value: /tmp/.config}
            - {name: VLLM_CPU_KVCACHE_SPACE, value: "1"}
          ports: [{containerPort: 8000}]
          startupProbe: {httpGet: {path: /health, port: 8000}, periodSeconds: 10, failureThreshold: 90}
          readinessProbe: {httpGet: {path: /health, port: 8000}, periodSeconds: 10}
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
---
apiVersion: v1
kind: Service
metadata: {name: vllm, namespace: p12-13-vllm}
spec:
  selector: {app: vllm}
  ports: [{port: 8000, name: http}]
```

In the script the image line holds `${VLLM_IMAGE}`, and the block above shows
it filled in. The commands that apply it:

```bash
kubectl -n "$NS" create configmap prom-config --from-file=prometheus.yml
envsubst '$PROM_IMAGE' <prom.yaml | kubectl apply -f - | grep -E 'deployment'
envsubst '$VLLM_IMAGE' <vllm.yaml | kubectl apply -f - | grep -E 'deployment|service/'
kubectl -n "$NS" rollout status deploy/prom --timeout=240s
kubectl -n "$NS" rollout status deploy/vllm --timeout=900s
```

Runner, not reproducible on a small host (runner step 4):

<!-- gate: output -->
```
configmap/prom-config created
deployment.apps/prom created
deployment.apps/vllm created
service/vllm created
Waiting for deployment "prom" rollout to finish: 0 of 1 updated replicas are available...
deployment "prom" successfully rolled out
Waiting for deployment "vllm" rollout to finish: 0 of 1 updated replicas are available...
deployment "vllm" successfully rolled out

check: vLLM is ready: ok
```

**What did not work the first time.** The first two runner runs never got a
ready server. The vLLM container restarted until the rollout gave up: the
first run at the Deployment's [progress deadline][s6progress], which is 600
seconds by default, and the second at the script's 1500 second limit. The last
lines of the log were a traceback ending in `Engine core initialization
failed`.

The Service is named `vllm`. Kubernetes injects environment variables for the
Services of a namespace into every Pod in it, and for a Service named `vllm`
that includes `VLLM_PORT=tcp://...` ([Service environment
variables][s6env]). vLLM reads `VLLM_PORT` as its own port setting, and its
`get_vllm_port` in
[`vllm/envs.py`](https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/envs.py)
refuses a URI. The engine core then fails to start.

The first two runs' logs did not keep the line that names the cause. This
explanation is inferred from the source and from the fix, not read from a
captured message. The fix is the one field in the Deployment above,
`enableServiceLinks: false`. It stops the kubelet from injecting service
variables into the Pod, and the third run started.

This is also a small hardening step. With service links on, every Pod in a
namespace receives the address of every Service in it, whether it needs them
or not. A reader who names a Service `vllm` will meet the failure, and a
reader who does not still gains from the field. The namespace stays at
`restricted`, as runner step 1 shows.

**Runner step 5: the KV cache, against the formula.** The output of this step
is in the memory arithmetic section above, with the formula worked beside it.
vLLM logged `CPU KV cache size: 23,296 tokens`, against the formula's 23,302
for `VLLM_CPU_KVCACHE_SPACE=1`, and a maximum concurrency of 45.50x for 512
tokens per request.

**Runner steps 6 and 7: a closed-model sweep.** Step 6 sends one warm-up
request, then runs k6 at 1, 2, 4, 8 and 16 virtual users against the server.
A closed model means each user waits for an answer before sending the next
request. The helper `sweep_point` is a variant of the simulator part's. It
runs k6 for 30 s, not 20 s. It waits 18 s, not 11 s, before it reads the
gauges, and it averages them over 10 s, not 8 s. It reports the mean time to
first token and the mean inter-token latency over the run, from the `_sum` and
`_count` series, and not a p95. It has no end-to-end column. The changed
queries are the two latency ones below, with `N` as the run length in seconds,
and the 10 s window on the three gauge queries:

```promql
increase(vllm:time_to_first_token_seconds_sum{job="vllm"}[Ns]) / increase(vllm:time_to_first_token_seconds_count{job="vllm"}[Ns])
increase(vllm:inter_token_latency_seconds_sum{job="vllm"}[Ns]) / increase(vllm:inter_token_latency_seconds_count{job="vllm"}[Ns])
avg_over_time(vllm:num_requests_running{job="vllm"}[10s])
```

The third line is one of the three gauge queries, and the job label is `vllm`.
The `ttft_ms` column below is therefore a mean, and it cannot be compared with
the `ttft_p95_ms` column of Part 2.

```bash
kubectl -n "$NS" exec deploy/prom -- wget -qO- --header 'Content-Type: application/json' --post-data '{"model":"smollm2","prompt":"warm up","max_tokens":4}' http://vllm:8000/v1/completions | jq -c '{model, usage}'
for c in 1 2 4 8 16; do sweep_point $c; done
```

Runner, not reproducible on a small host (runner step 6):

<!-- gate: output -->
```
{"model":"smollm2","usage":{"prompt_tokens":2,"total_tokens":6,"completion_tokens":4,"completion_tokens_details":null}}
c=1: LOAD vus=1 thr_per_s=0.61 requests=19 avg_ms=1646 p50_ms=1638 p95_ms=1677 max_ms=1730 failed=0
c=2: LOAD vus=2 thr_per_s=1.02 requests=32 avg_ms=1968 p50_ms=1964 p95_ms=2026 max_ms=2054 failed=0
c=4: LOAD vus=4 thr_per_s=1.49 requests=48 avg_ms=2602 p50_ms=2592 p95_ms=2648 max_ms=2655 failed=0
c=8: LOAD vus=8 thr_per_s=1.56 requests=52 avg_ms=4939 p50_ms=5115 p95_ms=5291 max_ms=5368 failed=0
c=16: LOAD vus=16 thr_per_s=1.57 requests=60 avg_ms=9219 p50_ms=10200 p95_ms=10397 max_ms=10398 failed=0
```

Step 7 joins the k6 numbers with the server's gauges in one table, and checks
Little's law, N = X x R, where X is throughput and R the average latency. The
law is covered in the load, knee and headroom section of
[06.06][ch0606].

```bash
awk -F'\t' 'BEGIN{printf "%4s %8s %8s %8s %8s %8s %7s %9s %8s %9s\n","vus","thr/s","avg_ms","p95_ms","running","waiting","kv","ttft_ms","itl_ms","tokens/s"}
  {printf "%4d %8.2f %8d %8d %8.2f %8.2f %7.4f %9.0f %8.1f %9.1f\n",$1,$2,$3,$4,$5,$6,$7,$8*1000,$9*1000,$10}' sweep.tsv
awk -F'\t' '{printf "Little: vus=%2d  thr x avg latency (k6) = %5.2f\n", $1, $2*$3/1000}' sweep.tsv
```

Runner, not reproducible on a small host (runner step 7):

<!-- gate: output -->
```
 vus    thr/s   avg_ms   p95_ms  running  waiting      kv   ttft_ms   itl_ms  tokens/s
   1     0.61     1646     1677     0.80     0.00  0.0110       227     45.7      17.1
   2     1.02     1968     2026     1.70     0.30  0.0221       355     51.9      29.3
   4     1.49     2602     2648     3.00     0.70  0.0442       726     60.4      43.9
   8     1.56     4939     5291     3.30     4.00  0.0442      2996     64.2      46.2
  16     1.57     9219    10397     3.40    12.00  0.0442      7673     64.4      47.7
Little: vus= 1  thr x avg latency (k6) =  1.00
Little: vus= 2  thr x avg latency (k6) =  2.01
Little: vus= 4  thr x avg latency (k6) =  3.88
Little: vus= 8  thr x avg latency (k6) =  7.70
Little: vus=16  thr x avg latency (k6) = 14.47

check: a queue forms past max-num-seqs: ok
check: no queue at 1 and 2 users: ok
check: Little's law holds on the k6 numbers within 15 percent: ok
```

Read the table in four places. The queue is close to empty up to two users
(0.30 waiting at two) and grows from four: 0.70 at four users, then 4.00 at
eight and 12.00 at sixteen. Throughput stops rising at four users, by the same
rule as in Part 2: doubling from 4 to 8 users takes throughput from 1.49 to
1.56 requests per second, under 10 percent, so the knee is 4. The KV gauge
peaks at 0.0442, so the cache does not limit this run. Mean time to first
token goes from 227 ms to 7673 ms across the sweep, and inter-token latency
goes from 45.7 to 64.4 ms. Both are means, not p95. The last column is the
whole engine's output in tokens per second, 17.1 at one user and 47.7 at
sixteen. Little's law holds within 15 percent, and 14.47 against 16 users is
the loosest row.

What matches the simulator is the shape: the knee at 4, the queue at 8 and 16
users with 4 and 12 waiting, and a cache that is nearly empty. The knee
coincides with `--max-num-seqs 4`, and this run cannot say why. The server
asks for 2 CPUs on a shared 4 vCPU runner, so a plateau at about 1.5 requests
per second could be the slot limit or CPU saturation. The gauges point
away from a clean slot story: the running count averages 3.30 and 3.40, not
4, and 0.70 requests wait at 4 users. Telling the two apart needs another
point, for example a second run with `--max-num-seqs 8` to see whether the
knee moves, and this chapter did not run it. In the simulator the cause is
known, because the slot limit and the time factor are configured. What does
not match is the speed. The latencies here are measured on a shared CPU, and the
simulator's are configured, so the two cannot be compared as speeds. The
average running count at 8 and 16 users is 3.30 and 3.40, under the 4 slots.
The gauges are 10 second averages, and this chapter did not investigate why
they sit under 4. One plausible reason, untested here, is the gap between a
request's arrival and the next scheduler step: a sample can see a free slot and
a waiting request together. The per-step token budget is another candidate.

**Runner step 8: prefix caching.** The same 150-word prompt is sent four
times, and the prefix cache counters are read before and after. vLLM hashes
each KV block by its tokens and the blocks before it, and the
engine arguments turn prefix caching on by default for an ordinary generative
model (see [arg_utils.py][s2r12]).

```bash
H0=$(prom_q 'sum(vllm:prefix_cache_hits_total{job="vllm"})'); Q0=$(prom_q 'sum(vllm:prefix_cache_queries_total{job="vllm"})')
k6start prefix prefix 1 30s
k6finish prefix
sed -n 's/.*msg="\(PREFIX [^"]*\)".*/\1/p' prefix.log
sleep 3
H1=$(prom_q 'sum(vllm:prefix_cache_hits_total{job="vllm"})'); Q1=$(prom_q 'sum(vllm:prefix_cache_queries_total{job="vllm"})')
echo "prefix cache over the run: hits +$(awk -v a="$H1" -v b="$H0" 'BEGIN{printf "%.0f", a-b}') tokens of +$(awk -v a="$Q1" -v b="$Q0" 'BEGIN{printf "%.0f", a-b}') queried"
```

Runner, not reproducible on a small host (runner step 8):

<!-- gate: output -->
```
PREFIX n=1 ms=1963
PREFIX n=2 ms=1252
PREFIX n=3 ms=1254
PREFIX n=4 ms=1262
prefix cache over the run: hits +1152 tokens of +1960 queried
```

The first request took 1963 ms. The next three took 1252, 1254 and 1262 ms,
within 10 ms of each other. Over the run the counters show 1,152 hits out of
1,960 queried tokens, so most of the repeated prompt came from the cache.

The counters also support the block size of 128. Each prompt is 1,960 / 4 =
490 tokens. vLLM caches only whole blocks, and not the final token, so at most
489 tokens can hit. With 128-token blocks that is 3 x 128 = 384 per repeat, and
three repeats give 1,152, which is the observed count. With 64-token blocks it
would be 7 x 64 = 448 per repeat, and 1,344 in all. The simulator part shows
the same whole-block pattern: 768 = 4 x 12 x 16.

**Runner step 9: the footprint.** The step reads what the lab holds while
everything still runs. The Pod table shows the requests the scheduler reads.
The same step also ran `docker stats`, `nproc` and `df`, and their output
follows the table.

```bash
kubectl -n "$NS" get pods --field-selector=status.phase=Running -o custom-columns=NAME:.metadata.name,CPU_REQ:.spec.containers[0].resources.requests.cpu,MEM_REQ:.spec.containers[0].resources.requests.memory,MEM_LIMIT:.spec.containers[0].resources.limits.memory
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "$NODE"
nproc
df -h / | tail -1 | awk '{print "disk: " $2 " total, " $4 " free"}'
```

Runner, not reproducible on a small host (runner step 9):

<!-- gate: output -->
```
NAME                    CPU_REQ   MEM_REQ   MEM_LIMIT
prom-575489447d-wz6dd   100m      128Mi     256Mi
vllm-7877dccdd4-8t5jl   2         3Gi       6Gi
NAME                      CPU %     MEM USAGE / LIMIT
bookstore-control-plane   10.49%    5.27GiB / 15.61GiB
4
disk: 145G total, 78G free
```

The kind node container uses 5.27 GiB of 15.61 GiB. The vLLM Pod asks for 2 CPU
and 3Gi, which is why this part needs a runner.

**Runner step 10: tear down.** The namespace goes with the lab. The last check
reads the namespace back and expects it to be gone.

```bash
kubectl delete ns "$NS" --wait=true --timeout=300s
kubectl get ns "$NS" 2>&1 | head -2
```

Runner, not reproducible on a small host (runner step 10):

<!-- gate: output -->
```
namespace "p12-13-vllm" deleted
Error from server (NotFound): namespaces "p12-13-vllm" not found

checks failed: 0
```

### The block 12.14 copies

[12.14][c12-14] takes its scaling targets from this chapter,
so the values it needs are listed here once, and they stay as they are. Two
parts of the block are shown earlier and are not repeated: the rules file
`rules.yml`, in the metrics section, and the k6 script `load.js`, in Part 2.
Copy them from there unchanged.

The image pins, with the tag in each comment:

```text
vllm/vllm-openai-cpu@sha256:5af55dea0e78377c16e1c54d328e6a39134d62ea6c88374fd6bebe2918977a35 # v0.35.0-x86_64
ghcr.io/llm-d/llm-d-inference-sim:v1.1.0@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617 # v1.1.0
quay.io/prometheus/prometheus:v3.17.0@sha256:6f3b8b7ead4fb2d146b89503b5d244ee51dfa58316badee0fabbbca78c141438 # v3.17.0
grafana/k6:2.4.0@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276 # 2.4.0
```

The simulator's arguments for `sim-a`. `sim-b` is the same template with
`--inter-token-latency=45ms`, the only difference between the two engines.
The options are documented in the simulator's
[v1.1.0 configuration reference][s4r5].

```yaml
# Container args fragment for sim-a.
args:
  - --model=chat-sim
  - --port=8000
  - --max-num-seqs=4
  - --max-model-len=1024
  - --latency-calculator=per-token
  - --prefill-overhead=30ms
  - --prefill-time-per-token=2ms
  - --inter-token-latency=25ms
  - --time-factor-under-load=1.5
  - --enable-kvcache
  - --kv-cache-size=64
  - --block-size=16
```

The nine metric names the rules and the sweep queries read:

- `vllm:num_requests_running`
- `vllm:num_requests_waiting`
- `vllm:kv_cache_usage_perc`
- `vllm:time_to_first_token_seconds`
- `vllm:inter_token_latency_seconds`
- `vllm:e2e_request_latency_seconds`
- `vllm:generation_tokens_total`
- `vllm:prefix_cache_hits_total`
- `vllm:prefix_cache_queries_total`

The sweep queries, from Part 2, with `sim-a` as the job label and `N` as the
run length in seconds:

```promql
avg_over_time(vllm:num_requests_running{job="sim-a"}[8s])
avg_over_time(vllm:num_requests_waiting{job="sim-a"}[8s])
max_over_time(vllm:kv_cache_usage_perc{job="sim-a"}[8s])
histogram_quantile(0.95, sum by (le) (increase(vllm:time_to_first_token_seconds_bucket{job="sim-a"}[Ns])))
increase(vllm:e2e_request_latency_seconds_sum{job="sim-a"}[Ns]) / increase(vllm:e2e_request_latency_seconds_count{job="sim-a"}[Ns])
increase(vllm:generation_tokens_total{job="sim-a"}[Ns]) / N
```

The gate numbers and the knee, at 4 users for 20 seconds on `sim-a`:

| Value | Number |
|---|---|
| Knee, the user count where doubling adds under 10 percent throughput | 4 |
| Baseline p95 at the knee | 1065 ms |
| Gate: p95 under 1.25 times the baseline | 1331 ms |
| Baseline throughput at the knee | 3.77 requests per second |
| Gate: throughput at least 0.8 times the baseline | 3.02 requests per second |

The job label `sim-a`, the rules file, the four-slot configuration and the
metric names above are what 12.14 depends on. Rename none of them without
changing 12.14 too. These are simulator numbers: 12.14 takes the method and
the targets from them, and it does not read them as the speed of a model.

## Cited, not run

None of the following was run. No output from them appears above.

- **GPU behaviour.** The runner had no GPU. vLLM's default
  `gpu_memory_utilization` depends on the platform. The
  [cache config](https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/config/cache.py)
  sets it to 1.0 with the extensible KV cache on CUDA and ROCm, and to 0.92
  otherwise. Nothing here shows GPU behaviour: tensor parallelism, FP8 and
  INT4 throughput and the Qwen2.5-7B-Instruct memory arithmetic are formulas
  and citations only. The sources are the
  [model card](https://huggingface.co/Qwen/Qwen2.5-7B-Instruct), the
  [quantization study](https://arxiv.org/abs/2411.02355) and vLLM's
  [quantization page](https://github.com/vllm-project/vllm/blob/v0.35.0/docs/features/quantization/README.md).
- **`vllm:num_requests_waiting_by_reason`.** vLLM v0.35.0 splits the waiting
  count into `capacity` and `deferred`, and the reasons sum to
  `vllm:num_requests_waiting`, per the
  [logger source](https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/v1/metrics/loggers.py).
  The simulator does not serve it, and the CPU run did not print it, so the
  chapter reads only the total.
- **Speculative decoding.** The vLLM README describes it as a way to "reduce
  inter-token latency under medium-to-low QPS, memory-bound workloads". See the
  [speculative decoding README](https://github.com/vllm-project/vllm/blob/v0.35.0/docs/features/speculative_decoding/README.md).
  No number here measures it.
- **llama.cpp and GGUF.** An optional part of the plan that was dropped for
  size and not tried. A llama.cpp server would carry over the lessons on
  queueing and the knee. It would not carry over the metric names or the KV
  cache management, which are its own.
- **SGLang and TensorRT-LLM.** Not run. See the
  [SGLang](https://github.com/sgl-project/sglang) and
  [TensorRT-LLM](https://github.com/NVIDIA/TensorRT-LLM) repositories.
- **Flags recommended and not run.** `--no-enable-prefix-caching`,
  `--kv-cache-dtype`, `--kv-cache-memory-bytes` and `--quantization` are named
  in the knobs section. No run here sets them, and the chapter shows no output
  from them.
- **What sets the knee on CPU.** The real-vLLM sweep has a knee at 4 users,
  the same as `--max-num-seqs`. The run does not separate the slot limit from
  CPU saturation on a shared runner. A run with `--max-num-seqs 8` would
  show whether the knee moves, and it was not made.
- **`vllm bench serve`, guidellm and genai-perf.** Named, not run. The load in
  this chapter came from k6, which the guide already teaches.

## How it works under the hood

A vLLM engine does not finish one request before it starts the next, and it
does not wait for a batch to fill. It runs continuous batching. At each
iteration of the decode loop, the scheduler decides which sequences run in
the next step. A sequence that produces its last token leaves the batch at
that step, and a waiting request can join at the next one. The batch changes
at iteration granularity. Nothing waits for a whole batch window to close.

Three conditions keep a request in the queue, and the metrics section above
names them: every slot is taken, the KV cache has no free block, or the
scheduler defers the request for a transient reason. Each one leaves a
different mark on the metrics. vLLM's logger splits
`vllm:num_requests_waiting` by reason into `capacity` and `deferred`, and the
reasons sum to the total. This chapter does not map the slot limit onto one of
those reasons. Read the loggers file at the tag before you alert on a reason,
because the exact condition is set there.

### Why the queue forms at 8 users and the cache is free

The sweep in Part 2 ran the engine with `max-num-seqs` set to 4. Its table is
in step 5.

Up to 4 users nothing waits. From 8 users the waiting count is the number
of users minus the 4 slots: 8 minus 4 is 4, and 16 minus 4 is 12. Throughput
stays at 3.77 requests per second from 4 users on. That point is the
knee. Past it, extra users add queue time and no extra completions.

The cache is not the limit in this sweep. The requests carry 40-word prompts,
and the requests wait for a slot, not for blocks. A dashboard that shows a
free cache and a growing queue is telling you the slot count is the limit.
Raising the cache size will not shorten that queue.

Little's law is the check on these numbers. With no think time, the number of
requests in flight, N, equals throughput, X, times the time each request
spends in the system, R. So R is N divided by X. For the five rows of the
sweep, N divided by X gives 704, 826, 1061, 2122 and 4244 ms. The k6 averages
in step 4 are 706, 827, 1060, 2064 and 3949 ms. The two agree at the low end
and drift apart at 16 users, where the gap is the largest. The check in step 6
accepts that, and a gap much wider than this one would mean something in the
measurement is wrong. The law is taught with the capacity model in
[06.06][ch0606] (its load, knee and headroom section),
so it is not repeated here.

### How the scheduler spends blocks

The KV cache is paged. The PagedAttention paper describes the design as
"inspired by the classical virtual memory and paging techniques in operating
systems" ([arXiv 2309.06180](https://arxiv.org/abs/2309.06180)). Each
sequence keeps a block table. The table maps the sequence's logical token
positions to physical KV blocks, and the scheduler takes new blocks from a
shared pool as the sequence grows. A block holds a fixed number of tokens.

The block size is set per engine. The config default in vLLM v0.35.0 is 64
tokens, a platform can change an unset size, and the CPU platform sets 128.
The CPU run did not set one, and its log does not print the size, so it most
likely used 128. Keep 64 as the config default that other backends may also
change. The simulator's lab run uses blocks of 16 tokens.
The simulator accepts 8, 16, 32, 64 and 128 for `block-size`, as its
[configuration
reference](https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/configuration.md)
lists. Smaller blocks waste less space at the end of each sequence. Larger
blocks mean fewer table entries to manage.

Prefix caching shares blocks between requests. vLLM hashes each block from
its own tokens and the prefix before it. The hash uses sha256 by default
since v0.11. Two requests that start with the same prefix map to the same
physical blocks, so the second request does not prefill those tokens again.
Prefix caching is on by default for ordinary generative models at v0.35.0
(see [arg_utils.py][s2r12]). The [prefix caching
design][prefix] describes the hash.

The simulator follows the same idea. It tracks resident token blocks, and a
cache hit is not prefilled. With `prefill-time-per-token` set, a hit lowers
the simulated time to first token, as the
[KV cache notes](https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/kv-cache.md)
describe.

Preemption is what the engine does when the cache runs out of blocks while
requests are running. The vLLM metrics document says that in v1 the strategy
is preemption and recompute, and that swapping blocks out to CPU memory was
removed ([metrics design][vmetrics]), so a preempted request's blocks are
freed and its tokens are recomputed later. The counter is
`vllm:num_preemptions_total`, defined in [loggers.py][loggers]. The simulator
reports 0 for it because it does not preempt, so the lab cannot show a
preemption at all. See the [simulator
metrics](https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/metrics.md).

### Why a ratio over an idle engine reads NaN

A rate is computed over the samples in a window. When the engine is idle, its
counters stop rising, and the rate over the window is 0. A ratio of two such
rates is 0 over 0, which is `NaN`, and a comparison with `NaN` is false. The
lab's step 10 shows it. An alert that compares against the series sees a value
that is never above the threshold. That is also the alert's blind spot, which
the step 10 discussion in Part 5 describes.

Step 10 of the lab shows the effect. The load ran for 80 seconds with 16
users. The 1-minute bad-TTFT share rose from 0.30 at 10 seconds to 1.00 at
67 seconds, and the alert went to firing at 21 seconds. The load had ended
by 90 seconds. The 5-second share read `NaN` from that point on, because
its window held no first tokens, and the alert cleared. The 1-minute share
stayed at 1.00 for a while longer, because its window still held the slow
requests. The 30-second p95 read `NaN` from 122 seconds. The alert did not
fire for the idle engine.

Step 11 reads the other service-level recording rules 40 seconds into the
overload. The values were `llm:itl:mean_30s` at 0.03749834721660342,
`llm:tokens_per_second:rate30s` at 89.37931034482759, and
`llm:prefix_cache_hit:ratio_rate30s` at 0. The prefix hit ratio is zero there
because the overload requests did not repeat a prefix.

Two more points follow from the same data. Time to first token includes queue
time. A first token cannot leave the engine before the request leaves the
queue, so the wait for a slot sits inside the TTFT that the histogram
records. The p95 from `histogram_quantile` is interpolated between bucket
bounds. A threshold such as 0.5 seconds can be read exactly only when that
value is one of the histogram's bucket bounds. Check the `/metrics` output for
the bounds before you trust a threshold.

## Production notes

> **In production:** scale out by adding engines, one engine per GPU or per
> set of GPUs, and let a router spread requests across them. Autoscaling the
> engine count is covered in [12.14][c12-14], and routing
> across engines in [12.15](15-inference-routing-and-multi-host-serving.md).
> The picker's own `llm_d_epp_*` series are covered there, not here. > Tensor
> parallelism splits one model across several GPUs. This chapter cites it and
> does not run it. Add it only after one engine passes its gate on one GPU,
> and measure the change with the same gate.

> **In production:** an engine upgrade can rename a metric. The vLLM logger
> at v0.35.0 has no `gpu_cache_usage_perc`. The name became
> `kv_cache_usage_perc`. The project's own dashboard fix, [PR 27133][pr27133],
> treats the old name as outdated. A dashboard built on the old name shows no
> data after the upgrade, and no alert fires, because the series is absent.
> Pin the engine by digest, read the release notes before each upgrade, and
> check every dashboard query against `/metrics` on the new version.

> **In production:** keep a gate baseline for each hardware SKU and each model
> revision. A baseline recorded on one GPU type says nothing about another.
> The gate in this chapter compares a new run with a stored baseline. Store
> the baseline next to the image digest and the model commit it measured.

> **In production:** keep `/metrics` inside the namespace. The metrics
> endpoint shows queue depth, cache use and request timings, which are useful
> to an attacker who is mapping the service. Only Prometheus and the load
> generator should reach it. The four NetworkPolicies in Part 1 do that, and
> [12.09](09-securing-llm-serving-and-model-supply-chain.md) shows a request
> to `/metrics` refused at the network layer.

> **In production:** set `enableServiceLinks: false` on every engine Pod. With
> the field left on, the kubelet adds a set of environment variables for every
> Service in the namespace. Those variables expose addresses the engine does
> not need, and a Service named `vllm` adds `VLLM_PORT=tcp://...`, which vLLM
> reads as its own port setting and refuses (Part 6). The Quick Reference form
> sets the field.

> **In production:** take the KV cache size from the engine's startup log, and
> not from the formula alone. The formula leaves out activations and other
> overhead. The engine logs the size it actually allocated, and that number
> is the one to use when you compare a run with the arithmetic.

> **In production:** bound every load test with `activeDeadlineSeconds` on
> the Job that runs it. A test with no deadline can run past the window it was
> meant for, hold a slot on the engine, and skew the next gate. The deadline
> ends the Job even when the test hangs.

> **In production:** a failed gate is a result, not an incident to hide. Exit
> code 99 from k6 means a threshold failed. Keep the step that runs k6 as a
> required check, and do not retry it until it passes. Record the run, the
> thresholds and the baseline it was compared with.

## Quick Reference

Engine Pod. A fragment for the Pod spec, with no `kind:` line. The image is
pinned by digest, and the tag sits in a comment. Replace the placeholders
with the numeric user and group the image declares. The model and port flags
come from the lab script, `labs/12-13.sh`.

```yaml
spec:
  automountServiceAccountToken: false
  enableServiceLinks: false
  securityContext:
    runAsNonRoot: true
    runAsUser: <the numeric UID the image declares>
    runAsGroup: <its GID>
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: engine
      image: vllm/vllm-openai-cpu@sha256:5af55dea0e78377c16e1c54d328e6a39134d62ea6c88374fd6bebe2918977a35 # v0.35.0-x86_64
      args: ["--max-num-seqs", "4"]    # model and port flags: see the lab
      env:
        - {name: VLLM_NO_USAGE_STATS, value: "1"}
        - {name: DO_NOT_TRACK, value: "1"}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources: {}                    # requests and a memory limit, per 01.03
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

Metric names, as the vLLM v0.35.0 design document and logger define them:

- `vllm:num_requests_waiting`, the requests waiting for a slot or for blocks
- `vllm:num_requests_waiting_by_reason`, the same count split by `capacity`
  and `deferred`
- `vllm:kv_cache_usage_perc`, the KV cache in use, as a fraction from 0 to 1
- `vllm:num_preemptions_total`, the preemption counter; read the design
  document for what it counts
- `vllm:time_to_first_token_seconds`, a histogram; query its `_bucket` series

Four PromQL queries. Run them against the engine's Prometheus, and widen the
window only after you have checked that samples exist.

```promql
vllm:num_requests_waiting
vllm:kv_cache_usage_perc
histogram_quantile(
  0.95,
  sum by (le) (rate(vllm:time_to_first_token_seconds_bucket[1m]))
)
1 - sum(rate(vllm:time_to_first_token_seconds_bucket{le="0.5"}[1m]))
  / sum(rate(vllm:time_to_first_token_seconds_count[1m]))
```

The last query is the share of first tokens later than 0.5 seconds. Its
`le` value must be a bucket bound of the histogram.

k6 gate thresholds, as the lab sets them from its baseline (1.25 times the
baseline p95 and 0.8 times the baseline throughput):

```javascript
export const options = {
  thresholds: {
    http_req_failed: ['rate<0.01'],
    http_req_duration: ['p(95)<1331'],
    iterations: ['rate>=3.02'],
  },
};
```

The two limits are the baseline of one engine on one model. Regenerate them
when the engine changes on purpose, and never edit them by hand to turn a
red job green. When a threshold fails, k6 exits with code 99, which is
`ThresholdsHaveFailed` in the k6 exit codes. CI must treat 99 as a failed
check, the same as any other non-zero exit. The short form of a threshold, and
`abortOnFail`, are in the [k6 thresholds][k6thr] page.

The two formulas:

- Little's law: N = X x R, where N is the requests in flight, X the
  throughput in requests per second, and R the mean time in the system in
  seconds. Use it to check a sweep, not to predict one.
- KV capacity in tokens: (GPU memory x utilization - weight bytes) / KV bytes
  per token, where KV bytes per token is 2 x layers x KV heads x head
  dimension x bytes per element. The result is an upper bound, so take the
  real figure from the startup log.

## Test your understanding

1. A dashboard shows the KV cache 87.5 percent free and four requests
   waiting. What is the limit, and what would you change first?

    <details>
    <summary>Show answer</summary>

    The cache is not the limit. A cache that is 87.5 percent free has room for
    blocks, so the four waiting requests are waiting for a slot, which is the
    `max-num-seqs` limit. Adding cache memory will not shorten the queue. Check
    the slot count and the waiting reasons before you touch the cache.

    </details>

2. In the sweep, throughput stops rising at 4 users. Why is 4 the knee?

    <details>
    <summary>Show answer</summary>

    The engine runs 4 sequences at once, because `max-num-seqs` is 4. Up to that
    point every user has a slot, and the waiting count is 0. From 8 users the
    waiting count is the user count minus 4. The extra users add queue time, and
    throughput stays near 3.77 requests per second.

    </details>

3. You run the Little check on a sweep row and the numbers disagree by a
   factor of three. Name two causes that are worth checking first.

    <details>
    <summary>Show answer</summary>

    The check assumes N, X and R describe the same requests over the same window.
    Two causes are common. The window may include warm-up or cool-down time, when
    the request count and the latencies are not steady. The load generator may
    add think time, which the plain N = X x R check does not include. Fix the
    window and the model, then run the check again. A check that fails for a
    known reason is still useful, because the failure shows which assumption the
    run broke.

    </details>

4. Qwen2.5-7B-Instruct has 7,615,616,512 parameters, so its FP8 weights take
   7,615,616,512 bytes at one byte each. A 24 GiB GPU runs at 0.90
   utilization. Using the KV size of 57,344 bytes per token, how many tokens
   fit?

    <details>
    <summary>Show answer</summary>

    Budget: 24 GiB is 25,769,803,776 bytes. At 0.90 that is 23,192,823,398.4
    bytes. Subtract the weights, 7,615,616,512 bytes, to leave 15,577,206,886.4
    bytes. Divide by 57,344 bytes per token and round down: 271,644 tokens. The
    figure assumes the KV cache stays at two bytes per element, as the formula
    above does, and it leaves out activations. The startup log of the engine
    gives the real size, so take the number you plan with from there.

    </details>

5. After an engine upgrade, the cache panel on a dashboard shows no data. The
   alert on the same metric never fired. What happened, and what do you check?

    <details>
    <summary>Show answer</summary>

    The metric was renamed. At v0.35.0 the old `gpu_cache_usage_perc` is gone,
    and the replacement is `kv_cache_usage_perc`. The panel and the alert both
    query a series that no longer exists, so the alert has nothing to evaluate
    and stays quiet. Read the release notes for the version you upgraded to,
    compare the names in `/metrics`, and update the queries. Check the alert
    after the change, with a load that makes the metric move.

    </details>

6. The gate step runs k6 and the run exits 99. What does the CI step do, and
   what does it not do?

    <details>
    <summary>Show answer</summary>

    Exit code 99 means a threshold failed, so the baseline comparison did not
    hold. The CI step must fail the job, and it must not retry the run until it
    passes. A retry that passes hides the regression that the gate exists to
    catch. The step records the run and the thresholds it used. The baseline
    that the run was compared with is the one for the same hardware SKU and model
    revision. In the lab, the baseline run exits 0, and a deliberately slower
    engine with 45 ms inter-token latency exits 99.

    </details>

7. Security: why does the NetworkPolicy admit only the k6 Pods and the
   Prometheus Pod, and what does an open `/metrics` reveal?

    <details>
    <summary>Show answer</summary>

    The engine's API is the place where prompts go, so it accepts traffic only
    from the Pods that need it. The load generator sends the test traffic, and
    Prometheus scrapes the metrics. Anything else in the cluster has no reason to
    reach the engine. An open `/metrics` endpoint shows queue depth, KV cache use,
    request timings and model names. That is a map of the service's load and
    capacity, useful to a caller who wants to time an attack or size a flood.
    Keep the endpoint in the namespace, and admit only the scraper.

    </details>

8. Security: a Service named `vllm` sits in a namespace where the engine
   Pod restarts. What do you check, and what does the Pod spec do about it?

    <details>
    <summary>Show answer</summary>

    Check the container's environment and its exit reason first. A Service named
    `vllm` makes the kubelet add environment variables that start with `VLLM_`,
    such as the port and host of that Service, to containers in the namespace.
    vLLM reads `VLLM_PORT` as its own port setting, so a value that is a URI
    can stop the engine on start and restart the container. The Pod spec sets
    `enableServiceLinks: false`, which stops the injection, and the Service can
    keep its name. In this chapter the cause is inferred from the source and the
    fix, not read from a captured log line, so the check on your own cluster is
    the environment of the running container and the last lines of its log.

    </details>

## Further reading

- PagedAttention, the paper behind the block table and the paging design:
  [arXiv 2309.06180](https://arxiv.org/abs/2309.06180).
- vLLM v0.35.0 metrics design document, the source of the metric names and
  the deprecation policy:
  [docs/design/metrics.md](https://github.com/vllm-project/vllm/blob/v0.35.0/docs/design/metrics.md).
- llm-d inference simulator v1.1.0 documentation: the
  [configuration reference](https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/configuration.md),
  the [metrics list](https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/metrics.md)
  and the
  [latency simulation](https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/latency-simulation.md).
- [arXiv 2411.02355](https://arxiv.org/abs/2411.02355), the quantization study
  behind the FP8, INT8 and INT4 trade-offs that the vLLM quantization page
  describes.
- [k6 thresholds](https://grafana.com/docs/k6/latest/using-k6/thresholds/),
  the syntax of the gate and the `abortOnFail` option.
- SGLang, an open-source inference framework licensed under Apache-2.0:
  [github.com/sgl-project/sglang](https://github.com/sgl-project/sglang).
- TensorRT-LLM, an NVIDIA open-source library for LLM inference on NVIDIA
  GPUs, mostly under Apache 2.0, with some parts under the NVIDIA Software
  License:
  [github.com/NVIDIA/TensorRT-LLM](https://github.com/NVIDIA/TensorRT-LLM).
- Speculative decoding, in the vLLM documentation: it aims to lower
  inter-token latency under medium-to-low request rates and in memory-bound
  workloads. EAGLE, MTP and draft models do best, and n-gram and suffix
  methods give a modest gain. This chapter cites the page and does not run
  it:
  [speculative decoding](https://github.com/vllm-project/vllm/blob/v0.35.0/docs/features/speculative_decoding/README.md).
- [Alerting on SLOs](https://sre.google/workbook/alerting-on-slos/), the SRE
  Workbook, for the burn-rate table and the two-window alert. It is the same
  source [06.07](../06-production-readiness/07-slos-and-error-budgets.md)
  cites.

[ch06]: 06-model-serving-and-inference.md
[ch09]: 09-securing-llm-serving-and-model-supply-chain.md
[ch0101]: ../01-core-workloads/01-pods.md#baseline
[ch0502]: ../05-security/02-pod-security.md
[ch0206]: ../02-networking/06-network-policies.md
[ch0606]: ../06-production-readiness/06-capacity-and-cost.md
[ch0607]: ../06-production-readiness/07-slos-and-error-budgets.md
[sim]: https://github.com/llm-d/llm-d-inference-sim/releases/tag/v1.1.0
[paged]: https://arxiv.org/abs/2309.06180
[prefix]: https://github.com/vllm-project/vllm/blob/v0.35.0/docs/design/prefix_caching.md
[sched]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/config/scheduler.py
[cache]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/config/cache.py
[loggers]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/v1/metrics/loggers.py
[vmetrics]: https://github.com/vllm-project/vllm/blob/v0.35.0/docs/design/metrics.md
[s2r4]: https://huggingface.co/Qwen/Qwen2.5-7B-Instruct
[s2r5]: https://huggingface.co/HuggingFaceTB/SmolLM2-135M-Instruct/raw/12fd25f77366fa6b3b4b768ec3050bf629380bac/config.json
[s2r6]: https://github.com/vllm-project/vllm/blob/v0.35.0/docs/features/quantization/README.md
[s2r7]: https://arxiv.org/abs/2411.02355
[s2r8]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/engine/arg_utils.py#L3006
[s2r9]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/config/cache.py#L186
[s2r10]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/platforms/cpu.py
[s2r11]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/config/cache.py#L271
[s2r12]: https://github.com/vllm-project/vllm/blob/v0.35.0/vllm/engine/arg_utils.py#L3107
[s2r13]: https://github.com/sgl-project/sglang
[s2r14]: https://github.com/NVIDIA/TensorRT-LLM
[s2r15]: https://github.com/vllm-project/vllm/blob/v0.35.0/docs/features/speculative_decoding/README.md
[simmetrics]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/metrics.md
[pr27133]: https://github.com/vllm-project/vllm/pull/27133
[k6thr]: https://grafana.com/docs/k6/latest/using-k6/thresholds/
[burn-rate]: ../06-production-readiness/07-slos-and-error-budgets.md#burn-rate
[burn-rate-exact]: ../06-production-readiness/07-slos-and-error-budgets.md#burn-rate-alerts-with-exact-windows
[s4r1]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49009895839
[s4r2]: https://github.com/llm-d/llm-d-inference-sim/releases/tag/v1.1.0
[s4r3]: https://github.com/grafana/k6/releases/tag/v2.4.0
[s4r4]: https://github.com/prometheus/prometheus/releases/tag/v3.17.0
[s4r5]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/configuration.md
[simkv]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/kv-cache.md
[k6codes]: https://github.com/grafana/k6/blob/v2.4.0/errext/exitcodes/codes.go
[l06]: ../06-production-readiness/06-capacity-and-cost.md
[l07]: ../06-production-readiness/07-slos-and-error-budgets.md
[lab]: ../examples/security-lab/labs/12-13.sh
[s6progress]: https://kubernetes.io/docs/concepts/workloads/controllers/deployment/#progress-deadline-seconds
[s6env]: https://kubernetes.io/docs/concepts/services-networking/service/#environment-variables
[c12-14]: 14-inference-autoscaling-and-cold-start.md
