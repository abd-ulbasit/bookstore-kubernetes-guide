import os, tempfile, unittest
import fleet
import serving_calc

QWEN7 = dict(params=7_615_616_512, bytes_per_param=2, kv_bytes_per_token=57_344, attention_heads=28, kv_heads=4)
QWEN32 = dict(params=32_763_876_352, bytes_per_param=2, kv_bytes_per_token=262_144, attention_heads=40, kv_heads=8)


class Rule(unittest.TestCase):
    def test_cache_room_matches_12_13_table(self):
        self.assertEqual(round(fleet.cache_tokens(7_615_616_512, 2, 57_344, 24, 0.9)), 138_839)

    def test_one_gpu_when_it_fits(self):
        self.assertEqual(fleet.gpus_per_replica(tokens_in_flight=64 * 2048, gpu_gib=80, usable=0.9, **QWEN7)[0], 1)

    def test_degree_divides_the_kv_heads(self):
        tp, _ = fleet.gpus_per_replica(tokens_in_flight=64 * 4096, gpu_gib=80, usable=0.9, **QWEN32)
        self.assertEqual((tp, QWEN32["kv_heads"] % tp), (2, 0))

    def test_whole_node_replica(self):
        self.assertEqual(fleet.gpus_per_replica(tokens_in_flight=32 * 32768, gpu_gib=80, usable=0.9, **QWEN32)[0], 8)

    def test_none_when_nothing_fits(self):
        self.assertEqual(fleet.gpus_per_replica(tokens_in_flight=10 ** 9, gpu_gib=80, usable=0.9, **QWEN7), (None, None))

    def test_smallest_dividing_degree_that_fits(self):
        self.assertEqual(fleet.gpus_per_replica(params=10 * 10 ** 9, bytes_per_param=2, kv_bytes_per_token=1000,
                                                attention_heads=12, kv_heads=6, tokens_in_flight=1, gpu_gib=9, usable=1.0)[0], 3)

    def test_degree_above_the_kv_heads_when_8_gpus_do_not_fit(self):
        tp, _ = fleet.gpus_per_replica(tokens_in_flight=3_000_000, gpu_gib=80, usable=0.9, **QWEN32)
        self.assertEqual(tp, 40)

    def test_every_degree_is_valid_for_the_model(self):
        for tokens in (262_144, 1_048_576, 3_000_000):
            tp, _ = fleet.gpus_per_replica(tokens_in_flight=tokens, gpu_gib=80, usable=0.9, **QWEN32)
            self.assertTrue(serving_calc.tensor_parallel_is_valid(40, 8, tp)[0])


class Sweep(unittest.TestCase):
    ROWS = [(1, 1.0, 0.2), (2, 1.9, 0.3), (4, 3.4, 1.0), (8, 3.5, 6.0)]

    def test_knee_is_where_doubling_stops_paying(self):
        self.assertEqual(fleet.knee(self.ROWS), 4)

    def test_planning_point_meets_the_slo(self):
        self.assertEqual(fleet.planning_point(self.ROWS, 2.0)[0], 4)
        self.assertEqual(fleet.planning_point(self.ROWS, 0.5)[0], 2)

    def test_no_point_means_no_plan(self):
        self.assertIsNone(fleet.planning_point(self.ROWS, 0.1))

    def test_never_plans_past_the_knee(self):
        self.assertLessEqual(fleet.planning_point(self.ROWS, 99)[0], fleet.knee(self.ROWS))

    def test_reads_the_sweep_file(self):
        with tempfile.NamedTemporaryFile("w", suffix=".tsv", delete=False) as f:
            f.write("c thr ttft\n1 1.0 0.2\n2 1.9 0.3\n")
        self.assertEqual(fleet.read_sweep(f.name)[1], (2, 1.9, 0.3)); os.unlink(f.name)


class Headroom(unittest.TestCase):
    def test_matches_06_06(self):
        self.assertEqual(fleet.zone_plan(16, 4, 3), (4, 5, 6))  # 06.06: 5 nodes, 24 Pods in 6 nodes

    def test_whole_node_replicas(self):
        self.assertEqual(fleet.zone_plan(9, 1, 3), (9, 10, 15))

    def test_regions(self):
        per, total, normal = fleet.region_plan(12, 3)
        self.assertEqual((per, total), (6, 18)); self.assertAlmostEqual(normal, 2 / 3)

    def test_two_regions_double(self):
        self.assertEqual(fleet.region_plan(10, 2)[1], 20)


class Cost(unittest.TestCase):
    def test_matches_12_08(self):
        self.assertAlmostEqual(fleet.usd_per_mtok(4.79, 1, 14991.62, 1), 0.0888, places=4)

    def test_slo_factor_raises_the_price(self):
        self.assertAlmostEqual(fleet.usd_per_mtok(4.79, 1, 14991.62, 0.5), 2 * 0.0888, places=3)

    def test_reserved_base_covers_the_flat_part(self):
        base, od, allres, mixed = fleet.reserve_plan([(20, 2), (4, 6)], 1, 10.0, 6.0)
        self.assertEqual(base, 2); self.assertLess(mixed, min(od, allres))

    def test_nothing_reserved_below_break_even(self):
        self.assertEqual(fleet.reserve_plan([(2, 4), (22, 0)], 1, 10.0, 6.0)[0], 0)

    def test_spot_break_even(self):
        self.assertAlmostEqual(fleet.spot_break_even(16.0, 4.0, 100), 108.0)

    def test_api_break_even(self):
        self.assertAlmostEqual(fleet.api_break_even(3.6, 1000, 0, 1, 0, 1.0), 1.0)

    def test_transfer_per_token(self):
        self.assertAlmostEqual(fleet.kv_transfer(57_344, 25, 0.8) * 1e9, 22937.6, places=1)


if __name__ == "__main__":
    unittest.main()
