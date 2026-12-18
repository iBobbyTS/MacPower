"""Bounded-lag analysis of recorded CLPC input, with no hardware write path."""

from __future__ import annotations

import argparse
import itertools
import json
from collections import Counter
from dataclasses import dataclass
from pathlib import Path

from .ceiling_evidence import (
    EVENT_AGE,
    P_DOMAINS,
    SAMPLE_AGE,
    check,
    ns,
    parse,
    power_edges,
    table,
    validate_samples,
)


@dataclass
class Run:
    # Segments are half-open. Carry the start until the predicate becomes false.
    begin: int | None = None
    last: int | None = None
    longest: int = 0
    total: int = 0
    count: int = 0
    worst_start: int | None = None

    def add(self, left, right):
        if right <= left:
            return
        if self.last != left:
            self.begin = left
            self.count += 1
        self.last = right
        self.total += right - left
        if right - self.begin > self.longest:
            self.longest = right - self.begin
            self.worst_start = self.begin

    def report(self):
        return {
            "longest_ns": self.longest,
            "total_ns": self.total,
            "count": self.count,
            "worst_start_ns": self.worst_start,
        }


def check_run(factory, software, limit, max_mhz):
    """Score the requested upper envelope, never allow a value above the table."""
    if software > max_mhz or factory > max_mhz:
        return "invalid"
    goal = min(factory, limit)
    if software > goal:
        return "high"
    if software < goal:
        return "low"
    return "equal"


def observations(events, samples, begin, end, period, offset, gate):
    if gate not in ("track", "independent", "paired"):
        raise ValueError(gate)
    mask = goal = None
    index = sample_index = 0
    online_since = [None, None]
    arrivals = [None, None]
    for now in range(begin + offset, end, period):
        while index < len(events) and events[index].receipt <= now:
            e = events[index]
            index += 1
            if e.kind in ("online", "offline"):
                mask = e.args[1]
                if e.args[0] in (1, 2):
                    i = e.args[0] - 1
                    online_since[i] = e.time if e.kind == "online" else None
                    arrivals[i] = None
            elif e.kind == "desired":
                goal = e.args[0]
            elif e.kind == "selection":
                arrivals[e.args[0]] = e
        while sample_index < len(samples) and ns(samples[sample_index]["end"]) <= now:
            sample_index += 1
        s = samples[sample_index - 1] if sample_index else None
        target = [None, None]
        for i, key in enumerate(("P0", "P1")):
            e = arrivals[i]
            if e is None or now - e.time >= EVENT_AGE:
                continue
            if gate != "track":
                if not (
                    mask
                    and mask & (2 << i)
                    and goal
                    and goal & (2 << i)
                    and online_since[i] is not None
                    and e.time >= online_since[i]
                ):
                    continue
                if not (
                    s
                    and s["ok"]
                    and s["validSensors"] == 112
                    and now - ns(s["end"]) < SAMPLE_AGE
                    and s[key]["ticksByMHz"]
                    and not s[key]["downTicks"]
                ):
                    continue
            target[i] = e.args[3]
        if gate == "paired" and None in target:
            target = [None, None]
        yield now, tuple(target)


def score(
    events,
    samples,
    levels,
    limit,
    period_ms=10,
    offset_ns=0,
    gate="track",
    begin=None,
    end=None,
    reference="selection",
    delay_ns=0,
):
    """If an ineligible poll returns control, assume immediate factory response.

    This is an optimistic open-loop counterfactual. Boot, sleep and changes
    in demand caused by the controller itself are not imputed.
    """
    check(
        limit in levels and period_ms > 0 and 0 <= offset_ns < period_ms * 1_000_000,
        "invalid cadence or cap",
    )
    check(reference in ("selection", "pmgr"), "unknown reference")
    check(delay_ns >= 0, "negative delay")
    start = ns(samples[0]["start"]) if begin is None else begin
    finish = ns(samples[-1]["end"]) if end is None else end
    check(
        ns(samples[0]["start"]) <= start < finish <= ns(samples[-1]["end"]),
        "outside samples",
    )
    commands = observations(
        events, samples, start, finish, period_ms * 1_000_000, offset_ns, gate
    )
    changes = {t + delay_ns: values for t, values in commands if t + delay_ns < finish}
    relevant = [
        e
        for e in events
        if e.kind in ("online", "offline", "selection")
        or (e.kind == "state" and e.args[0] in P_DOMAINS)
    ]
    cuts = sorted(
        {
            start,
            finish,
            *changes,
            *(e.time for e in relevant if start < e.time < finish),
        }
    )
    out = [
        {
            k: Run()
            for k in (
                "high",
                "low",
                "invalid",
                "offline",
                "unknown",
                "stock_high",
                "held_high",
                "stale_online",
            )
        }
        for _ in (0, 1)
    ]
    writes = [Counter(), Counter()]
    req = [None, None]
    mask = None
    native = [None, None]
    j = 0
    for t, stop in itertools.pairwise(cuts):
        while j < len(relevant) and relevant[j].time <= t:
            e = relevant[j]
            j += 1
            if e.kind in ("online", "offline"):
                mask = e.args[1]
                if e.args[0] in (1, 2):
                    native[e.args[0] - 1] = None
            elif reference == "selection" and e.kind == "selection":
                native[e.args[0]] = e.args[3]
            elif reference == "pmgr" and e.kind == "state":
                native[P_DOMAINS.index(e.args[0])] = levels[e.args[1]]
        for i in range(2):
            online = mask is not None and bool(mask & (2 << i))
            if t in changes:
                value = changes[t][i]
                target = None if value is None else min(value, limit)
                if target != req[i]:
                    action = "release" if target is None else "change"
                    writes[i][action] += 1
                    if mask is None:
                        writes[i]["unknown_" + action] += 1
                    elif not online:
                        writes[i]["offline_" + action] += 1
                    req[i] = target
            if mask is None:
                out[i]["unknown"].add(t, stop)
            elif not online:
                out[i]["offline"].add(t, stop)
            elif native[i] is None:
                out[i]["unknown"].add(t, stop)
            else:
                r = native[i]
                v = r if req[i] is None else req[i]
                category = check_run(r, v, limit, levels[-1])
                if category != "equal":
                    out[i][category].add(t, stop)
                if category == "high":
                    out[i]["stock_high" if req[i] is None else "held_high"].add(t, stop)
                if v > r:
                    out[i]["stale_online"].add(t, stop)
    return {
        f"P{i}": {
            **{k: run.report() for k, run in values.items()},
            "would_change": dict(writes[i]),
        }
        for i, values in enumerate(out)
    }


def load_case(root, fixture):
    levels = table(fixture)
    events, first, last = parse(root / "events.log", levels)
    power_edges(events)
    samples = list(map(json.loads, (root / "residency.jsonl").read_text().splitlines()))
    validate_samples(samples, first, last, levels)
    return events, samples, levels


def results(directory, fixture, begin=None, end=None):
    data = load_case(directory, fixture)
    if begin is not None and end is not None:
        check(begin < end, "empty slice")
    simulated = {}
    for gate in ("track", "independent", "paired"):
        simulated[gate] = {}
        for ref in ("selection", "pmgr"):
            series = {}
            for ms in (1, 5, 10, 20, 50, 100, 250):
                result = score(
                    *data, 3096, ms, gate=gate, begin=begin, end=end, reference=ref
                )
                series[ms] = result
            simulated[gate][ref] = series
    return {
        "frequency_mhz": 3096,
        "hard_limit_mhz": data[2][-1],
        "cadences": simulated,
        "all_levels_10ms": {
            limit: score(*data, limit, 10, begin=begin, end=end) for limit in data[2]
        },
        "latency_sensitivity": {
            d: score(*data, 3096, 10, begin=begin, end=end, delay_ns=d * 1_000_000)
            for d in (1, 5, 20, 100, 500, 900, 1000)
        },
    }


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("directory", type=Path)
    p.add_argument("fixture", type=Path)
    p.add_argument("--begin", type=ns)
    p.add_argument("--end", type=ns)
    args = p.parse_args()
    print(
        json.dumps(
            results(args.directory, args.fixture, args.begin, args.end), indent=2
        )
    )
