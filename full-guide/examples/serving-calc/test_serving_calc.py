"""Tests for serving_calc.py. Most expected values come from a published
worked example or from a source file, named in the test; the rest check
invariants. Run with
    python3 -I -m unittest -v test_serving_calc
from this directory."""
import contextlib
import io
import unittest

import serving_calc as sc

GIB = sc.GIB
M70 = sc.MODELS["llama-3.1-70b"]
M8 = sc.MODELS["llama-3.1-8b"]


class TensorParallelRule(unittest.TestCase):
    # vllm/config/model.py:1687 and vllm/model_executor/layers/linear.py:1150, v0.35.0.
    def test_heads_must_divide(self):
        # vLLM discussion 1041: falcon-7b, 71 heads, tensor parallel 2.
        ok, why = sc.tensor_parallel_is_valid(71, 71, 2)
        self.assertFalse(ok)
        self.assertIn("not divisible", why)
        # vLLM issue 4232: Qwen1.5-32B, 40 heads, tensor parallel 6.
        self.assertFalse(sc.tensor_parallel_is_valid(40, 8, 6)[0])

    def test_llama_70b_degrees(self):
        # Llama 3 paper Table 3: 64 heads, 8 KV heads.
        self.assertEqual(sc.tensor_parallel_choices(64, 8), [1, 2, 4, 8, 16])
        ok, why = sc.tensor_parallel_is_valid(64, 8, 16)
        self.assertTrue(ok)
        self.assertIn("replicated on 2 ranks", why)

    def test_qwen_7b_degrees(self):
        # 12.13's card: 28 heads, 4 KV heads. 7 divides 28 but not 4.
        self.assertEqual(sc.tensor_parallel_choices(28, 4), [1, 2, 4])
        self.assertFalse(sc.tensor_parallel_is_valid(28, 4, 7)[0])
        self.assertFalse(sc.tensor_parallel_is_valid(28, 4, 8)[0])

    def test_kv_heads_per_gpu(self):
        self.assertEqual(sc.kv_heads_per_gpu(8, 4), 2)
        self.assertEqual(sc.kv_heads_per_gpu(8, 8), 1)
        self.assertEqual(sc.kv_heads_per_gpu(8, 16), 1)  # replicated, not split


class Weights(unittest.TestCase):
    def test_hf_llama31_table(self):
        # Hugging Face Llama 3.1 blog: 70B is 140 GB in FP16, 70 in FP8, 35 in INT4;
        # 405B is 810 GB in FP16 and 405 GB in FP8.
        self.assertEqual(sc.weights_per_gpu_bytes(70e9, sc.DTYPE_BYTES["fp16"]), 140e9)
        self.assertEqual(sc.weights_per_gpu_bytes(70e9, sc.DTYPE_BYTES["fp8"]), 70e9)
        self.assertEqual(sc.weights_per_gpu_bytes(70e9, sc.DTYPE_BYTES["int4"]), 35e9)
        self.assertEqual(sc.weights_per_gpu_bytes(405e9, sc.DTYPE_BYTES["fp16"]), 810e9)

    def test_hf_node_examples(self):
        # The same page: 405B FP8 on one 8 x H100 node (640 GB), 70B on 4 x A100.
        self.assertAlmostEqual(sc.weights_per_gpu_bytes(405e9, 1, tp=8) / 1e9, 50.625)
        self.assertEqual(sc.weights_per_gpu_bytes(70e9, 2, tp=4), 35e9)
        self.assertLess(sc.weights_per_gpu_bytes(405e9, 1, tp=8), 80 * GIB)

    def test_pipeline_divides_too(self):
        self.assertEqual(sc.weights_per_gpu_bytes(405e9, 1, tp=8, pp=2), 405e9 / 16)


class KvCache(unittest.TestCase):
    def per_token(self, m, tp=1, pp=1):
        return sc.kv_bytes_per_token_per_gpu(m["layers"], m["kv_heads"], sc.head_dim(m), 2, tp, pp)

    def test_hf_kv_table(self):
        # Hugging Face Llama 3.1 blog, FP16 KV: 8B 15.62 GB and 70B 39.06 GB at 128k
        # tokens, 70B 4.88 GB at 16k; the GB are GiB and 128k is 128,000 tokens.
        self.assertEqual(self.per_token(M8), 131_072)
        self.assertEqual(self.per_token(M70), 327_680)
        self.assertAlmostEqual(self.per_token(M8) * 128_000 / GIB, 15.62, delta=0.01)
        self.assertAlmostEqual(self.per_token(M70) * 128_000 / GIB, 39.06, delta=0.01)
        self.assertAlmostEqual(self.per_token(M70) * 16_000 / GIB, 4.88, delta=0.01)

    def test_nvidia_blog_llama2_7b(self):
        # NVIDIA, "Mastering LLM Techniques": Llama 2 7B, 16 bit, one sequence of
        # 4,096 tokens: 1 x 4096 x 2 x 32 x 4096 x 2 bytes, "~2 GB".
        per_token = sc.kv_bytes_per_token(32, 32, 128)
        self.assertEqual(per_token, 524_288)
        self.assertEqual(per_token * 4096, 2 * GIB)

    def test_scaling_book_llama2_13b(self):
        # JAX Scaling Book: Llama 2 13B, one 8,192-token sequence in bf16 is 6.7 GB.
        m = sc.MODELS["llama-2-13b"]
        kv = sc.kv_bytes_per_token(m["layers"], m["kv_heads"], sc.head_dim(m)) * 8192
        self.assertAlmostEqual(kv / 1e9, 6.7, delta=0.05)

    def test_tensor_parallel_shares_the_kv_heads(self):
        self.assertEqual(self.per_token(M70, tp=4), 327_680 // 4)
        self.assertEqual(self.per_token(M70, tp=8), 327_680 // 8)

    def test_past_the_kv_heads_the_cache_stops_shrinking(self):
        # tp 16 on 8 KV heads: one head per rank, replicated, so a rank stores
        # twice what 327,680 / 16 would suggest.
        self.assertEqual(self.per_token(M70, tp=16), 327_680 // 8)

    def test_pipeline_splits_layers(self):
        self.assertEqual(self.per_token(M70, pp=2), 327_680 // 2)

    def test_matches_chapter_12_13(self):
        # 12.13: Qwen2.5-7B, 57,344 bytes per token; BF16 weights 14.19 GiB; a 24 GiB
        # card at 0.90 leaves 7.41 GiB and 138,839 tokens.
        q = sc.MODELS["qwen2.5-7b"]
        p = sc.plan(q, 24, tp=1, dtype="bf16", utilization=0.9, max_model_len=32768)
        self.assertEqual(p["kv_per_token"], 57_344)
        self.assertAlmostEqual(p["weights_gib"], 14.19, delta=0.005)
        self.assertAlmostEqual(p["budget_gib"], 7.41, delta=0.005)
        self.assertAlmostEqual(p["tokens"], 138_839, delta=1)
        self.assertAlmostEqual(p["sequences"], 4.2, delta=0.05)

    def test_budget_never_negative(self):
        self.assertEqual(sc.kv_budget_per_gpu_bytes(24, 0.9, 30 * GIB), 0.0)

    def test_overhead_comes_off_the_budget(self):
        a = sc.kv_budget_per_gpu_bytes(80, 0.9, 35e9)
        b = sc.kv_budget_per_gpu_bytes(80, 0.9, 35e9, overhead_gib=6)
        self.assertAlmostEqual((a - b) / GIB, 6)


class Decode(unittest.TestCase):
    def test_scaling_book_pop_quiz(self):
        # JAX Scaling Book: 30B dense int8 model, 16 TPU v5e chips at 8.2e11 B/s,
        # 100 kB of KV per token, 8,192 context, batch 4: "about 2.5 ms".
        kv_seq = 100e3 * 8192
        step = sc.decode_step_seconds(30e9, kv_seq, 4, 8.2e11, gpus=16)
        self.assertAlmostEqual(step * 1000, 2.5, delta=0.05)

    def test_ceiling_is_the_inverse(self):
        per_seq, total = sc.decode_ceiling_tokens_per_s(0.005, batch=4)
        self.assertAlmostEqual(per_seq, 200)
        self.assertAlmostEqual(total, 800)

    def test_more_gpus_raise_the_ceiling(self):
        one = sc.decode_step_seconds(140e9, 0, 1, 3.35e12, gpus=2)
        two = sc.decode_step_seconds(140e9, 0, 1, 3.35e12, gpus=8)
        self.assertAlmostEqual(one / two, 4)

    def test_pipeline_stages_add_no_bandwidth(self):
        # One sequence runs the stages one after another: tp=8 x pp=2 has the
        # same decode ceiling as tp=8.
        args = ["report", "llama-3.1-405b", "--tp", "8"]
        lines = []
        for extra in ([], ["--pp", "2"]):
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                sc.main(args + extra)
            lines.append([l for l in buf.getvalue().splitlines() if "decode ceiling" in l][0])
        self.assertEqual(lines[0], lines[1])


class Wire(unittest.TestCase):
    def test_two_allreduces_per_layer(self):
        # Megatron-LM, arXiv 1909.08053: two all-reduces in the forward path per layer.
        self.assertEqual(sc.tp_allreduces_per_step(80), 160)

    def test_payload(self):
        # Llama 3.1 70B, batch 32, bf16: 160 messages of 32 x 8192 x 2 bytes.
        self.assertEqual(sc.tp_payload_bytes_per_step(80, 8192, 32), 160 * 32 * 8192 * 2)
        # Pipeline: one hand-off per boundary (PTD-P paper: b x s x h per microbatch).
        self.assertEqual(sc.pp_payload_bytes_per_step(8192, 32, 2), 32 * 8192 * 2)
        self.assertEqual(sc.pp_payload_bytes_per_step(8192, 32, 1), 0)


class Plan(unittest.TestCase):
    def test_70b_on_one_80_gib_card_does_not_fit(self):
        p = sc.plan("llama-3.1-70b", 80, tp=1)
        self.assertFalse(p["fits"])
        self.assertEqual(p["budget_gib"], 0.0)

    def test_70b_on_four(self):
        p = sc.plan("llama-3.1-70b", 80, tp=4, max_model_len=8192)
        self.assertTrue(p["fits"])
        self.assertAlmostEqual(p["weights_gib"], 32.60, delta=0.01)

    def test_invalid_degree_is_flagged(self):
        self.assertFalse(sc.plan("qwen2.5-7b", 80, tp=8)["tp_valid"])


if __name__ == "__main__":
    unittest.main()
