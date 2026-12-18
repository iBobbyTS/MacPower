"""Check the published summaries against the source-controlled replay inputs."""
import csv
import hashlib
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]
EVIDENCE = ROOT / "Research/Evidence"


def read_rows(path):
    with path.open(encoding="utf-8-sig", newline="") as stream:
        return list(csv.DictReader(stream))


class ResearchEvidenceTests(unittest.TestCase):
    def test_manifest_matches_normalized_files(self):
        entries = read_rows(EVIDENCE / "manifest.csv")
        self.assertTrue(entries)
        for row in entries:
            with self.subTest(file=row["file"]):
                data = (EVIDENCE / row["file"]).read_bytes()
                self.assertEqual(hashlib.sha256(data).hexdigest(), row["normalized_sha256"])

    def test_frequency_replay_keeps_low_factory_choices(self):
        inputs = ROOT / "Tests/Fixtures/CLPC"
        events = {"P0": [], "P1": [], "E": []}
        for path in inputs.rglob("*.csv"):
            for row in read_rows(path):
                selected = int(row["selected_MHz"])
                limit = int(row.get("merged_limit_MHz") or row["limit_MHz"])
                self.assertEqual(selected, min(int(row["demand_MHz"]), limit))
                events[row["cluster"]].append((selected, limit))

        summary = read_rows(EVIDENCE / "p-ceilings/replay.csv")
        sweep = read_rows(EVIDENCE / "p-sweep.csv")
        self.assertEqual([r["上限MHz"] for r in summary], [r["MHz"] for r in sweep])
        for row in summary:
            cap = int(row["上限MHz"])
            self.assertEqual(len(events["E"]), int(row["E原样保留"]))
            for cluster in ("P0", "P1"):
                with self.subTest(cap=cap, cluster=cluster):
                    choices = events[cluster]
                    self.assertEqual(sum(s < cap for s, _ in choices), int(row[cluster + "保留低档"]))
                    self.assertEqual(sum(s == cap for s, _ in choices), int(row[cluster + "原档相等"]))
                    self.assertEqual(sum(s > cap for s, _ in choices), int(row[cluster + "裁剪"]))
                    missed = sum(s < cap <= limit for s, limit in choices)
                    self.assertEqual(missed, int(row[cluster + "仅看上限会漏掉"]))
