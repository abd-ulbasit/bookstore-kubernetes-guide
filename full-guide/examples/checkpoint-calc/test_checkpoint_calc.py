"""Tests for checkpoint_calc. Most reproduce a published figure; the rest check invariants."""
import math
import unittest

import checkpoint_calc as c


class Published(unittest.TestCase):
    def test_zero_paper_gpt2_example(self):
        # ZeRO section 3.1: 2 + 2 + K = 16 bytes per parameter, so 1.5 B parameters need at least 24 GB.
        self.assertEqual(c.BYTES_PER_PARAM["training-state"], 16)
        self.assertEqual(c.ckpt_bytes(1.5e9, "training-state"), 24e9)

    def test_llama3_interruption_arithmetic(self):
        r = c.llama3_rates()
        self.assertTrue(r["ok"])                                  # 466 = 47 + 419
        self.assertAlmostEqual(r["hardware"], 326.82, places=2)   # 78 percent of 419
        self.assertAlmostEqual(r["per_day"], 7.759, places=3)
        self.assertAlmostEqual(r["mtbi_h"], 3.093, places=3)
        self.assertEqual(r["servers"], 2048)                      # 16,384 GPUs, 8 per server

    def test_young_formula(self):
        # sqrt(2 * 60 s * 36000 s) = sqrt(4,320,000)
        self.assertAlmostEqual(c.young_interval(60, 36000), math.sqrt(4_320_000))

    def test_daly_adds_restart_to_mtbf(self):
        self.assertAlmostEqual(c.daly_interval(60, 36000, 300), math.sqrt(2 * 60 * 36300))


class Invariants(unittest.TestCase):
    def test_write_time_scales_with_writers(self):
        one = c.write_seconds(100 * c.GIB, 1000)
        self.assertAlmostEqual(c.write_seconds(100 * c.GIB, 1000, 4), one / 4)

    def test_young_interval_minimises_waste(self):
        w, m, r = 60, 36000, 300
        best = c.young_interval(w, m)
        at = lambda t: c.waste_fraction(w, t, m, r)
        self.assertLess(at(best), at(best / 2))
        self.assertLess(at(best), at(best * 2))

    def test_goodput_at_young_interval(self):
        w, m, r = 60, 36000, 300
        tau = c.young_interval(w, m)
        # at tau = sqrt(2 C M) the waste is sqrt(2 C / M) + R / M
        self.assertAlmostEqual(c.waste_fraction(w, tau, m, r), math.sqrt(2 * w / m) + r / m)
        self.assertGreater(c.goodput(w, tau, m, r), 0.9)

    def test_goodput_never_negative(self):
        self.assertEqual(c.goodput(600, 600, 100, 100), 0.0)

    def test_measured_goodput(self):
        self.assertAlmostEqual(c.measured_goodput(100, 0.5, 100), 0.5)

    def test_fleet_mtbf_shrinks_with_nodes(self):
        self.assertAlmostEqual(c.fleet_mtbf_s(1e6, 100), 1e4)

    def test_spares_grow_with_repair_time_and_shrink_with_risk(self):
        a, _ = c.spares_needed(64, 0.003, 24)
        b, _ = c.spares_needed(64, 0.003, 240)
        self.assertLessEqual(a, b)
        loose, _ = c.spares_needed(64, 0.003, 48, 0.10)
        tight, _ = c.spares_needed(64, 0.003, 48, 0.001)
        self.assertLessEqual(loose, tight)

    def test_spares_meet_the_risk(self):
        s, mu = c.spares_needed(64, 0.003, 48, 0.01)
        self.assertLessEqual(1 - c.poisson_cdf(s, mu), 0.01)
        if s:
            self.assertGreater(1 - c.poisson_cdf(s - 1, mu), 0.01)

    def test_bad_input_is_refused(self):
        with self.assertRaises(ValueError):
            c.write_seconds(1, 0)


if __name__ == "__main__":
    unittest.main()
