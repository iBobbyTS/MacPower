"""Synthetic timing cases and independent enumeration of the polling phase."""

import itertools
import unittest
from pathlib import Path
from unittest.mock import Mock

from Research.ceiling_evidence import (
    Event,
    cadence,
    corroborate,
    gate_intervals,
    high_span,
    parse,
    power_edges,
    summarize,
    table,
)

LEVELS = table(Path(__file__).parent / "Fixtures/pmgr-mac16-5-26A434.json")


def active(end):
    return {
        "start": 0,
        "end": end,
        "ok": True,
        "validSensors": 112,
        "P0": {"downTicks": 0, "idleTicks": 0, "ticksByMHz": {"4512": 10}},
        "P1": {"downTicks": 0, "idleTicks": 0, "ticksByMHz": {"4512": 10}},
    }


class TimingTests(unittest.TestCase):
    def test_all_offsets_against_brute_force(self):
        # Include a period boundary, a wraparound arc, and adjacent intervals.
        for period in range(1, 15):
            for a, b, c, d in itertools.combinations_with_replacement(range(11, 22), 4):
                intervals = [(x, y) for x, y in ((a, b), (c, d)) if x < y]
                counts = [
                    sum(
                        any(x <= t < y for x, y in intervals)
                        for t in range(11 + offset, 22, period)
                    )
                    for offset in range(period)
                ]
                self.assertEqual(
                    cadence(intervals, 11, period),
                    {
                        "aligned": counts[0],
                        "minimum": min(counts),
                        "maximum": max(counts),
                    },
                )

    def test_superseded_and_missing_intent(self):
        up = Event("desired", 2, 20, (7, 3))
        down = Event("desired", 1, 19, (3, 7))
        off = Event("offline", 3, 21, (2, 3))
        self.assertEqual(power_edges([down, off]), [(2, down, off)])
        self.assertEqual(power_edges([down, up, off]), [(2, None, off)])
        self.assertEqual(power_edges([off]), [(2, None, off)])
        with self.assertRaises(ValueError):
            power_edges([off, off])

    def test_no_use_of_future_notifications(self):
        s = [active(0), active(0.000000030)]
        events = [
            Event("desired", 0, 0, (7, 3)),
            Event("online", 1, 1, (1, 3)),
            Event("online", 2, 2, (2, 7)),
            Event("selection", 3, 3, (1, 4512, 4512, 4512)),
            Event("selection", 4, 4, (0, 4512, 4512, 4512)),
            Event("selection", 5, 10, (1, 1260, 4512, 1260)),
            Event("desired", 11, 20, (3, 7)),
            Event("offline", 12, 21, (2, 3)),
        ]
        intervals = list(gate_intervals(events, s, 3096))
        by_time = {
            t: (state, target, native)
            for a, b, state, target, native in intervals
            for t in range(a, b)
        }
        self.assertNotIn(3, by_time)
        self.assertEqual(by_time[6], ("higher", (3096, 3096), (4512, 1260)))
        self.assertEqual(by_time[10][1], (3096, 1260))
        self.assertEqual(by_time[13][0], "offline")
        self.assertNotIn(20, by_time)
        s[0]["validSensors"] = 111
        self.assertFalse(list(gate_intervals(events, s, 3096)))

    def test_offline_selection_is_not_a_commit(self):
        events = [
            Event("offline", 1, 2, (2, 3)),
            Event("selection", 2, 3, (1, 1260, 4512, 1260)),
            Event("online", 4, 5, (2, 7)),
            Event("state", 5, 6, (8, 0)),
            Event("decision", 6, 7, (1, 1260, 4512, 1260)),
            Event("selection", 7, 8, (1, 1260, 4512, 1260)),
        ]
        result = summarize(events, LEVELS, 1, power_edges(events))
        self.assertEqual(result["pmgr_states"], 1)
        self.assertEqual(result["selections_while_offline"], {1260: 1})
        self.assertEqual(result["pmgr_while_offline"], 0)
        self.assertEqual(result["state_to_decision_ns"]["count"], 1)
        self.assertEqual(result["state_to_decision_ns"]["low"], 1)

    def test_require_same_domain_and_invalidate_on_power_edge(self):
        intervals = [(1, 20, "higher", (3096, 3096), (1260, 4512))]
        events = [
            Event("state", 1, 8, (8, 0)),
            Event("state", 3, 10, (3, 0)),
            Event("state", 5, 12, (3, 19)),
            Event("state", 8, 16, (3, 0)),
            Event("offline", 13, 22, (1, 5)),
            Event("online", 15, 24, (1, 7)),
        ]
        matches = list(corroborate(events, intervals, LEVELS))
        self.assertEqual([(a, b) for a, b, *_ in matches], [(3, 5), (8, 13)])

    def test_missed_trace_rejected(self):
        for body in (
            "lost",
            "selection 2 1 0 1260 1260 1260",
            "selection 1 1 0 1260 1260 1259",
            "selection 1 1 0 1260 1260 1260\nstate 0 2 3 0",
        ):
            fake = Mock()
            fake.read_text.return_value = f"start 0 0\n{body}\nend 3 1 0"
            with self.assertRaises(ValueError):
                parse(fake, LEVELS)

    def test_high_windows_exclude_idle_down_or_low_samples(self):
        samples = [{**active(i + 0.10), "before": i} for i in range(4)]
        self.assertEqual(high_span(samples, "P0", 3756), 2_900_000_000)
        for key, value in (
            ("idleTicks", 1),
            ("downTicks", 1),
            ("ticksByMHz", {"1260": 1, "4512": 99}),
        ):
            updated = [*samples]
            updated[2] = {**updated[2], "P0": {**updated[2]["P0"], key: value}}
            self.assertEqual(high_span(updated, "P0", 3756), 900_000_000)
