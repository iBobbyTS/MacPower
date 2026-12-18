"""使用本机 PMGR 的原始周期和 SRAM 表。所有比较均在内存中进行。"""
import unittest
from pathlib import Path

from Research.pmgr_dvd import ONE, budget, exact_factor, load_tables, preview


TABLES = load_tables(Path(__file__).parent / "Fixtures/pmgr-mac16-5-26A434.json")
P = TABLES["PCPU"]
E = TABLES["ECPU"]
PERIOD = 192000
THRESHOLD = 24000


class DVDTests(unittest.TestCase):
    def test_every_factor(self):
        # 用逐项扫描和整数除法分别校验频点查找、比例量化与初始状态。
        for table in (P, TABLES["PCPU1"], E):
            reached = set()
            previous_max = table[0]
            for q in range(ONE + 1):
                result = budget(table, q, PERIOD, THRESHOLD)
                target = (table[0] * (ONE - q) + table[-1] * q) // ONE
                hi = next(i for i in range(1, len(table)) if table[i] >= target)
                lo = hi - 1
                amount = (target - table[lo]) * ONE // (table[hi] - table[lo])
                high = amount * PERIOD // ONE
                expected = (table[lo], table[hi])
                if high < THRESHOLD:
                    expected = (table[lo],)
                elif PERIOD - high < THRESHOLD:
                    expected = (table[hi],)
                self.assertEqual((result.target, result.high_ticks, result.states),
                                 (target, high, expected))
                self.assertEqual(result.high_ticks + result.low_ticks, PERIOD)
                # 其他来源取更小系数时，任何候选上限都不能反向升高。
                self.assertGreaterEqual(max(result.states), previous_max)
                previous_max = max(result.states)
                if result.target in table:
                    self.assertEqual(result.states, (target,))
                    reached.add(target)
            self.assertEqual(reached, set(table))

    def test_lower_requests_and_exact_boundaries(self):
        rows = list(preview(TABLES, PERIOD, THRESHOLD))
        self.assertEqual(len(rows), 20)
        for cap, q, *_ in rows:
            if q:
                self.assertLess(budget(P, q - 1, PERIOD, THRESHOLD).target, cap)
            for key in ("PCPU", "PCPU1"):
                state = budget(TABLES[key], q, PERIOD, THRESHOLD)
                self.assertFalse(state.alternating)
                self.assertEqual(state.limit(state.high_ticks), cap)
                for request in (0, *P):
                    self.assertEqual(min(request, state.limit(state.high_ticks)),
                                     request if request <= cap else cap)
        self.assertEqual(rows[0], (1260, 0, 1020, 1020, 1020, 0))
        self.assertEqual(rows[-1], (4512, ONE, 2592, 2592, 2592, 0))

    def test_shared_factor(self):
        rows = list(preview(TABLES, PERIOD, THRESHOLD))
        self.assertIn((2868, 32406, 1797, 1788, 1788, 0), rows)
        self.assertIn((3096, 37001, 1907, 1788, 2112, 1), rows)
        self.assertIn((3756, 50301, 2226, 2112, 2352, 1), rows)

    def test_off_grid_target_is_not_a_ceiling(self):
        with self.assertRaises(ValueError):
            exact_factor(P, 3000)
        r = budget(P, 35066, PERIOD, THRESHOLD)
        self.assertEqual((r.target, r.states), (3000, (2868, 3096)))
        self.assertEqual((r.high_ticks, r.low_ticks), (111155, 80845))
        self.assertEqual(r.limit(THRESHOLD), 3096)
        self.assertEqual(r.limit(THRESHOLD - 1), 2868)

    def test_threshold_boundaries(self):
        # 相邻档的功率状态只在两项额度都足够时才交替。
        table = (1000, 1800)
        for q, states in [(8191, (1000,)), (8192, (1000, 1800)),
                          (57344, (1000, 1800)), (57426, (1800,))]:
            self.assertEqual(budget(table, q, PERIOD, THRESHOLD).states, states)

    def test_invalid_inputs(self):
        for q, period, threshold in [(-1, PERIOD, THRESHOLD), (ONE + 1, PERIOD, THRESHOLD),
                                     (0, PERIOD, 0), (1, 3999, 1000), (0, 0, 1)]:
            with self.assertRaises(ValueError):
                budget(P, q, period, threshold)


if __name__ == "__main__":
    unittest.main()
