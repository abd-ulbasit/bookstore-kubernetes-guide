"""Make one quantised or damaged copy of a GGUF model. Runs inside the llama.cpp full image.

Usage: damage.py VARIANT INSTRUCT_F16 BASE_F16 OUT
Quantised copies made by llama-quantize are not made here.
"""
import shutil, sys
import numpy as np
from gguf import GGUFReader

variant, inst, base, out = sys.argv[1:5]
shutil.copyfile(inst, out)
rng = np.random.default_rng(1227)
r = GGUFReader(out, "r+")
w = {t.name: t.data for t in r.tensors}  # writable views into the file
n_layers = 1 + max(int(n.split(".")[1]) for n in w if n.startswith("blk."))
L = f"blk.{n_layers // 2}."
before = {n: np.array(v) for n, v in w.items()}


def store(name, value):
    w[name][...] = value.astype(w[name].dtype)


if variant == "tok-special":  # the two chat markers lose their "control" type, as in a careless conversion
    f = r.fields["tokenizer.ggml.token_type"]
    toks = r.fields["tokenizer.ggml.tokens"]
    ids = [i for i in range(8) if bytes(toks.parts[toks.data[i]]).decode() in ("<|im_start|>", "<|im_end|>")]
    assert len(ids) == 2
    for i in ids:
        f.parts[f.data[i]][0] = 1  # NORMAL
    print(f"tok-special: token types of ids {ids} set to normal")
    sys.exit()
elif variant.startswith("merge"):  # base + scale * (instruct - base): a full-rank adapter at a wrong scale
    scale = int(variant[5:]) / 100
    b = {t.name: t.data for t in GGUFReader(base).tensors}
    assert b.keys() == w.keys()
    for n in w:
        x, y = b[n].astype(np.float32), w[n].astype(np.float32)
        store(n, x + scale * (y - x))
elif variant == "q3fake":  # 3-bit values in groups of 32, for a copy heavier than the engine's own types
    for n, v in w.items():
        if v.ndim == 2:
            g = v.astype(np.float32).reshape(v.shape[0], -1, 32)
            s = np.maximum(np.abs(g).max(-1, keepdims=True), 1e-12) / 3
            store(n, (np.round(g / s).clip(-3, 3) * s).reshape(v.shape))
elif variant == "zero-mlp":
    w[L + "ffn_gate.weight"][...] = 0
elif variant == "zero-attn":
    w[L + "attn_q.weight"][...] = 0
elif variant == "zero-layer":
    for n in w:
        if n.startswith(L):
            w[n][...] = 0
elif variant == "zero-head":  # 64 columns of the attention output matrix: one head's share
    w[L + "attn_output.weight"][:, :64] = 0
elif variant == "shuffle-mlp":
    n = L + "ffn_down.weight"
    store(n, rng.permutation(np.array(w[n]).ravel()).reshape(w[n].shape))
elif variant == "noise-attn":
    n = L + "attn_q.weight"
    v = w[n].astype(np.float32)
    store(n, v + 0.5 * v.std() * rng.standard_normal(v.shape, dtype=np.float32))
elif variant == "zero-rows":  # 1% of the vocabulary's embedding rows
    e = w["token_embd.weight"]
    e[rng.choice(e.shape[0], e.shape[0] // 100, replace=False)] = 0
elif variant in ("flip-exp", "flip-sign"):  # one bit of one value
    n = L + "ffn_gate.weight"
    u = w[n].view(np.uint16).reshape(-1)
    u[u.size // 3] ^= 1 << (14 if variant == "flip-exp" else 15)
else:
    sys.exit(f"unknown variant {variant}")

changed = [n for n in w if not np.array_equal(w[n].view(np.uint8), before[n].view(np.uint8))]
print(f"{variant}: {len(changed)} of {len(w)} tensors changed")
assert changed
