"""The one-second criterion applies to uninterrupted high time, not event counts."""

import unittest
from pathlib import Path

from Research.ceiling_deadline import Run, check_run, score
from Research.ceiling_evidence import NS, Event, table

LEVELS = table(Path(__file__).parent / "Fixtures/pmgr-mac16-5-26A434.json")


def sample(t):
    c = {"downTicks": 0, "ticksByMHz": {"4512": 100}}
    return {"ok": True, "validSensors": 112, "start": 0, "end": t, "P0": c, "P1": c}


def records(delay):
    return [
        Event("desired", 0, 0, (7, 3)),
        Event("online", 0, 0, (1, 3)),
        Event("online", 0, 0, (2, 7)),
        Event("selection", 0, 0, (0, 4512, 4512, 4512)),
        Event("selection", 0, 0, (1, 4512, 4512, 4512)),
        Event("selection", NS // 10, NS // 10 + delay, (0, 1260, 4512, 1260)),
    ]


class DeadlineTests(unittest.TestCase):
    def test_continuous_clock(self):
        r = Run()
        r.add(0, 700_000_000)
        r.add(700_000_000, NS)
        self.assertEqual(r.longest, NS)
        r.add(NS, NS + 1)
        self.assertGreater(r.longest, NS)
        r.add(2 * NS, 2 * NS + 500)
        self.assertEqual(r.count, 2)

    def test_asymmetric_ceiling(self):
        self.assertEqual(check_run(1260, 4512, 3096, 4512), "high")
        self.assertEqual(check_run(4512, 4513, 4512, 4512), "invalid")
        self.assertEqual(check_run(1260, 1260, 3096, 4512), "equal")
        self.assertEqual(check_run(4512, 3096, 3096, 4512), "equal")
        self.assertEqual(check_run(4512, 1260, 3096, 4512), "low")

    def test_user_example(self):
        # 4512 held until t=1, demand drops to 1260 at t=0.1.
        # A delayed delivery of a recent high snapshot keeps it above goal.
        ev = records(900_000_000)
        ev.insert(5, Event("selection", 90_000_000, 95_000_000, (0, 4512, 4512, 4512)))
        # Poll every 1s so the prior command persists between checks.
        out = score(ev, [sample(0), sample(1.2)], LEVELS, 4512, 1000)
        self.assertEqual(out["P0"]["high"]["longest_ns"], 900_000_000)
        self.assertEqual(out["P0"]["invalid"]["count"], 0)

    def test_offline_is_not_a_low_frequency(self):
        ev = records(0)
        ev.insert(5, Event("offline", 10_000_000, 80_000_000, (1, 5)))
        out = score(ev, [sample(0), sample(0.2)], LEVELS, 3096, 10)
        self.assertEqual(out["P0"]["offline"]["total_ns"], 190_000_000)
        self.assertEqual(out["P0"]["high"]["longest_ns"], 0)
        self.assertEqual(out["P0"]["would_change"]["offline_release"], 1)

    def test_expired_inputs_do_not_restart_timer(self):
        ev = records(0)[:5] + [Event("selection", NS, NS, (0, 4104, 4512, 4104))]
        out = score(ev, [sample(0), sample(2)], LEVELS, 3096, 10, gate="paired")
        self.assertEqual(out["P0"]["high"]["longest_ns"], 1_850_000_000)
        self.assertEqual(out["P1"]["high"]["longest_ns"], 1_850_000_000)
