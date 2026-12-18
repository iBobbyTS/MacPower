import unittest

from Research.ceiling_evidence import NS
from Research.guarded_follow_evidence import (
    last_at,
    longest_mismatch,
    supplementary,
    within,
)


class GuardedEvidenceTests(unittest.TestCase):
    def test_timeline(self):
        phases = [(0, 4512), (100, 1260), (120, 3096)]
        self.assertIsNone(last_at(phases, -1))
        self.assertEqual(last_at(phases, 100), 1260)
        self.assertEqual(within(phases, 1, 120), 1260)
        self.assertEqual(within(phases, 120, 150), 3096)

    def test_continuous_high_survives_request_changes(self):
        state = [(0, 4512), (NS + 1, 1260)]
        native = [(0, 4512), (NS // 2, 1260), (NS, 4512)]
        spans = longest_mismatch(0, 2 * NS, state, native, 3096)
        self.assertEqual(spans["high"]["longest_ns"], NS + 1)
        self.assertEqual(spans["above_hardware"]["count"], 0)
        self.assertEqual(spans["low"]["total_ns"], NS - 1)

    def test_missing_initial_and_above_hardware(self):
        d = longest_mismatch(0, 7, [(3, 4513)], [(0, 4512)], 3096)
        self.assertEqual(d["unknown"]["total_ns"], 3)
        self.assertEqual(d["above_hardware"]["longest_ns"], 4)

    def test_witness_when_occupancy_exceeds_low_request(self):
        data = [
            {"before": j, "end": j + 0.01, "P0": {"ticksByMHz": {"3096": 20_000_000}}}
            for j in range(6)
        ]
        native = [
            (0, 4512),
            (1.5 * NS, 1260),
            (1.6 * NS, 4512),
            (3.5 * NS, 1260),
            (3.6 * NS, 4512),
        ]
        result = supplementary(data, 0, 6 * NS, "P0", native, [(0, 3096)], [(0, 3096)])
        self.assertLess(result["rate_bound_ns"], result["no_rate_bound_ns"])
        self.assertEqual(result["unmatched"], [])
        result = supplementary(data, 0, 6 * NS, "P0", native, [(0, 3096)], [(0, 1260)])
        self.assertEqual(result["unmatched"], [1, 2, 3, 4, 5])
