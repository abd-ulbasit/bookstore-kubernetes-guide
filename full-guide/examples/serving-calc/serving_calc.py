#!/usr/bin/env python3
"""Serving calculators for chapter 12.17: memory per GPU, KV heads, decode.

Standard library only, Python 3.9 or newer. Formulas, not measurements: the
answers are floors that leave out activations, CUDA graphs and fragmentation,
so pass those as `overhead_gib`, measured on your own hardware.

    python3 -I serving_calc.py report llama-3.1-70b --gpu "H100 SXM" --tp 4
    python3 -I serving_calc.py tp llama-3.1-70b
    python3 -I serving_calc.py wire llama-3.1-70b --batch 32
"""
import argparse
import math
import sys

GIB = 1024 ** 3

# Bytes per value. "int4" is half a byte: two weights per byte.
DTYPE_BYTES = {"fp32": 4, "bf16": 2, "fp16": 2, "fp8": 1, "int8": 1, "int4": 0.5}

# Published model hyperparameters. layers, attention heads, KV heads, hidden
# size, parameters. Sources: Llama 3 paper Table 3 (arXiv 2407.21783) for the
# Llama 3.1 rows (parameters are the nominal 8B, 70B and 405B), the Qwen2.5-7B
# model card at commit a09a35458c70 for its row, and the JAX Scaling Book
# ("All About Transformer Inference") for Llama 2 13B. head_dim = hidden / heads.
MODELS = {
    "qwen2.5-7b": dict(layers=28, heads=28, kv_heads=4, hidden=3584, params=7_615_616_512),
    "llama-2-13b": dict(layers=40, heads=40, kv_heads=40, hidden=5120, params=13e9),
    "llama-3.1-8b": dict(layers=32, heads=32, kv_heads=8, hidden=4096, params=8e9),
    "llama-3.1-70b": dict(layers=80, heads=64, kv_heads=8, hidden=8192, params=70e9),
    "llama-3.1-405b": dict(layers=126, heads=128, kv_heads=8, hidden=16384, params=405e9),
}

# Vendor figures, read from the product pages on 2026-12-16. mem_gib is the
# printed capacity (use what nvidia-smi reports on your node); bw_gbs is memory
# bandwidth in GB/s (decimal); link_gbs is the NVLink figure, 0 when there is none.
GPUS = {
    "H100 SXM": dict(mem_gib=80, bw_gbs=3350, link_gbs=900,
                     url="https://www.nvidia.com/en-us/data-center/h100/"),
    "H100 NVL": dict(mem_gib=94, bw_gbs=3900, link_gbs=600,
                     url="https://www.nvidia.com/en-us/data-center/h100/"),
    "H200 SXM": dict(mem_gib=141, bw_gbs=4800, link_gbs=900,
                     url="https://www.nvidia.com/en-us/data-center/h200/"),
    "A100 80GB SXM": dict(mem_gib=80, bw_gbs=2039, link_gbs=600,
                          url="https://www.nvidia.com/en-us/data-center/a100/"),
    "L40S": dict(mem_gib=48, bw_gbs=864, link_gbs=0,
                 url="https://www.nvidia.com/en-us/data-center/l40s/"),
}


def head_dim(m):
    return m["hidden"] // m["heads"]


# ---------------------------------------------------------------------------
# The tensor-parallel rule. One function; 12.19 imports it and states it once.
# ---------------------------------------------------------------------------
def tensor_parallel_is_valid(num_attention_heads, num_kv_heads, tp):
    """Return (ok, reason) for a tensor-parallel degree, as vLLM v0.35.0 checks it.

    vllm/config/model.py:1687 refuses a degree that does not divide the
    attention heads. vllm/model_executor/layers/linear.py:1150 splits the KV
    heads over the ranks when there are more KV heads than ranks (the degree
    must divide them), and otherwise gives each rank one KV head, replicated
    tp / kv_heads times (the KV heads must divide the degree).
    """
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


def tensor_parallel_choices(num_attention_heads, num_kv_heads, limit=16):
    return [t for t in range(1, limit + 1)
            if tensor_parallel_is_valid(num_attention_heads, num_kv_heads, t)[0]]


def kv_heads_per_gpu(num_kv_heads, tp):
    """KV heads one rank stores: a share when tp < kv heads, otherwise one."""
    return num_kv_heads // tp if tp < num_kv_heads else 1


# ---------------------------------------------------------------------------
# Memory
# ---------------------------------------------------------------------------
def weights_per_gpu_bytes(params, bytes_per_param, tp=1, pp=1):
    """Weights one GPU holds: the total over tp x pp. Ignores the few layers a
    rank keeps whole (norms) and uneven pipeline stages."""
    return params * bytes_per_param / (tp * pp)


def kv_bytes_per_token(layers, kv_heads, hd, kv_bytes=2):
    """12.13's formula: one key and one value per layer per KV head."""
    return 2 * layers * kv_heads * hd * kv_bytes


def kv_bytes_per_token_per_gpu(layers, kv_heads, hd, kv_bytes=2, tp=1, pp=1):
    """What one GPU stores per token: its pipeline stage's layers (the largest
    stage, when the split is uneven) and its tensor-parallel share of KV heads."""
    return kv_bytes_per_token(math.ceil(layers / pp), kv_heads_per_gpu(kv_heads, tp), hd, kv_bytes)


def kv_budget_per_gpu_bytes(gpu_gib, utilization, weights_bytes, overhead_gib=0.0):
    """What is left for the KV cache on one GPU, never below zero."""
    return max(0.0, gpu_gib * GIB * utilization - weights_bytes - overhead_gib * GIB)


def plan(model, gpu_gib, tp=1, pp=1, dtype="bf16", kv_dtype="bf16", utilization=0.9,
         overhead_gib=0.0, max_model_len=8192):
    """One model on tp x pp GPUs of gpu_gib each. Returns the numbers as a dict."""
    m = MODELS[model] if isinstance(model, str) else model
    ok, why = tensor_parallel_is_valid(m["heads"], m["kv_heads"], tp)
    w = weights_per_gpu_bytes(m["params"], DTYPE_BYTES[dtype], tp, pp)
    per_tok = kv_bytes_per_token_per_gpu(m["layers"], m["kv_heads"], head_dim(m),
                                         DTYPE_BYTES[kv_dtype], tp, pp)
    budget = kv_budget_per_gpu_bytes(gpu_gib, utilization, w, overhead_gib)
    tokens = int(budget // per_tok)
    return dict(tp=tp, pp=pp, tp_valid=ok, tp_reason=why, weights_gib=w / GIB,
                kv_per_token=per_tok, budget_gib=budget / GIB, tokens=tokens,
                sequences=tokens / max_model_len, fits=budget > 0 and tokens >= max_model_len)


# ---------------------------------------------------------------------------
# Decode: bound by memory bandwidth
# ---------------------------------------------------------------------------
def decode_step_seconds(param_bytes, kv_bytes_per_seq, batch, bandwidth_bytes_per_s, gpus=1):
    """Lower bound on one decode step: every weight and every cached token is
    read once per step. The JAX Scaling Book's form: (batch x KV size +
    parameter size) / total memory bandwidth. Pass the tensor-parallel degree
    as `gpus`: pipeline stages run one after another for a single sequence, so
    they add no bandwidth. Leaves out collectives, kernel launches and compute,
    so a real step is slower."""
    return (batch * kv_bytes_per_seq + param_bytes) / (gpus * bandwidth_bytes_per_s)


def decode_ceiling_tokens_per_s(step_seconds, batch=1):
    """Tokens per second per sequence is 1 / step; the whole batch makes batch / step."""
    return 1.0 / step_seconds, batch / step_seconds


# ---------------------------------------------------------------------------
# What the parallel splits put on the wire (payload only, no cost model)
# ---------------------------------------------------------------------------
def tp_allreduces_per_step(layers):
    """Two all-reduces per transformer layer in the forward pass (Megatron-LM,
    arXiv 1909.08053, section 3): one after attention, one after the MLP."""
    return 2 * layers


def tp_payload_bytes_per_step(layers, hidden, batch, act_bytes=2):
    """Sum of the all-reduce message sizes in one decode step: each message is
    batch x hidden values."""
    return tp_allreduces_per_step(layers) * batch * hidden * act_bytes


def pp_payload_bytes_per_step(hidden, batch, pp, act_bytes=2):
    """One send of batch x hidden values over each of the pp - 1 stage boundaries."""
    return (pp - 1) * batch * hidden * act_bytes


# Link figures in GB/s, from the vendor pages read on 2026-12-16: H100 SXM
# NVLink, a PCIe Gen5 slot (H100 page), and one 400 Gb/s ConnectX-7 port
# (400 / 8 = 50 GB/s).
# The NVLink and PCIe figures are the vendor's bidirectional totals; the NIC
# figure is one direction, so the rows are not like for like.
LINKS = {"NVLink (H100 SXM)": 900, "PCIe Gen5": 128, "400 Gb/s NIC": 50}


# ---------------------------------------------------------------------------
# Command line
# ---------------------------------------------------------------------------
def _report(a):
    m = MODELS[a.model]
    g = GPUS[a.gpu]
    gib = a.gpu_gib if a.gpu_gib else g["mem_gib"]
    bw = a.bw_gbs if a.bw_gbs else g["bw_gbs"]
    name = a.gpu
    if a.gpu_gib or a.bw_gbs:
        name = f"{gib:g} GiB GPU" + (f" at {bw:g} GB/s" if a.bw_gbs else "")
    p = plan(a.model, gib, a.tp, a.pp, a.dtype, a.kv_dtype, a.util,
             a.overhead_gib, a.max_model_len)
    pb = m["params"] * DTYPE_BYTES[a.dtype]
    kv_seq = kv_bytes_per_token(m["layers"], m["kv_heads"], head_dim(m), DTYPE_BYTES[a.kv_dtype]) * a.context
    # One sequence passes the pipeline stages one after another, so a stage adds
    # no memory bandwidth to its step: only the tensor-parallel degree divides it.
    step = decode_step_seconds(pb, kv_seq, a.batch, bw * 1e9, a.tp)
    per_seq, total = decode_ceiling_tokens_per_s(step, a.batch)
    print(f"{a.model} {a.dtype} on {a.tp * a.pp} x {name} (tp={a.tp}, pp={a.pp}), "
          f"{gib:g} GiB each, utilization {a.util}, overhead {a.overhead_gib} GiB")
    print(f"  tensor parallel {a.tp}: {'valid' if p['tp_valid'] else 'INVALID'} ({p['tp_reason']})")
    print(f"  weights per GPU        {p['weights_gib']:8.2f} GiB")
    print(f"  KV bytes per token/GPU {p['kv_per_token']:8d}")
    print(f"  left for the KV cache  {p['budget_gib']:8.2f} GiB per GPU")
    print(f"  tokens in the cache    {p['tokens']:8d}  ({p['sequences']:.1f} sequences of {a.max_model_len})")
    print(f"  serves max-model-len   {'yes' if p['fits'] else 'NO'}")
    print(f"  decode ceiling, batch {a.batch}, context {a.context}: {step * 1000:.2f} ms/step, "
          f"{per_seq:.0f} tokens/s per sequence, {total:.0f} in total")
    return 0 if p["fits"] else 1


def _wire(a):
    m = MODELS[a.model]
    tp_b = tp_payload_bytes_per_step(m["layers"], m["hidden"], a.batch)
    pp_b = pp_payload_bytes_per_step(m["hidden"], a.batch, a.pp)
    print(f"{a.model}, batch {a.batch}, bf16 activations")
    print(f"  tensor parallel: {tp_allreduces_per_step(m['layers'])} all-reduces per step, "
          f"{tp_b / 1e6:.1f} MB of messages")
    print(f"  pipeline parallel, {a.pp} stages: {pp_b / 1e6:.2f} MB handed over per step")
    for name, gbs in LINKS.items():
        print(f"  payload over {name:<18s} {tp_b / (gbs * 1e9) * 1000:6.3f} ms (tensor), "
              f"{pp_b / (gbs * 1e9) * 1000:6.3f} ms (pipeline)")
    return 0


def _tp(a):
    m = MODELS[a.model]
    print(f"{a.model}: {m['heads']} attention heads, {m['kv_heads']} KV heads")
    for t in range(1, a.limit + 1):
        ok, why = tensor_parallel_is_valid(m["heads"], m["kv_heads"], t)
        print(f"  tp={t:<2d} {'ok     ' if ok else 'refused'} {why}")
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("report", help="memory and decode ceiling for one setup")
    r.add_argument("model", choices=sorted(MODELS))
    r.add_argument("--gpu", choices=sorted(GPUS), default="H100 SXM")
    r.add_argument("--gpu-gib", type=float, default=0, help="capacity in GiB, as nvidia-smi reports it")
    r.add_argument("--bw-gbs", type=float, default=0, help="memory bandwidth in GB/s")
    r.add_argument("--tp", type=int, default=1)
    r.add_argument("--pp", type=int, default=1)
    r.add_argument("--dtype", choices=sorted(DTYPE_BYTES), default="bf16")
    r.add_argument("--kv-dtype", choices=sorted(DTYPE_BYTES), default="bf16")
    r.add_argument("--util", type=float, default=0.9)
    r.add_argument("--overhead-gib", type=float, default=0.0)
    r.add_argument("--max-model-len", type=int, default=8192)
    r.add_argument("--batch", type=int, default=1)
    r.add_argument("--context", type=int, default=8192)
    r.set_defaults(fn=_report)
    w = sub.add_parser("wire", help="bytes the tensor and pipeline splits put on a link")
    w.add_argument("model", choices=sorted(MODELS))
    w.add_argument("--batch", type=int, default=32)
    w.add_argument("--pp", type=int, default=2)
    w.set_defaults(fn=_wire)
    t = sub.add_parser("tp", help="which tensor-parallel degrees a model accepts")
    t.add_argument("model", choices=sorted(MODELS))
    t.add_argument("--limit", type=int, default=16)
    t.set_defaults(fn=_tp)
    a = ap.parse_args(argv)
    return a.fn(a)


if __name__ == "__main__":
    sys.exit(main())
