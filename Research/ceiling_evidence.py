"""Offline checks for Mac16,5 / 26A434. No hardware, tracing, or write operations."""

from __future__ import annotations

import argparse
import itertools
import json
from collections import Counter
from dataclasses import dataclass
from decimal import Decimal
from pathlib import Path
from statistics import median

NS = 1_000_000_000
SAMPLE_AGE = 150_000_000
EVENT_AGE = 880_000_000
# Performance domain positions in this board's PMGR perf-domains property.
P_DOMAINS = (3, 8)


def ns(value):
    return int(Decimal(str(value)) * NS)


def check(ok, reason):
    if not ok:
        raise ValueError(reason)


def table(path):
    data = json.loads(path.read_text())
    check((data["model"], data["build"]) == ("Mac16,5", "26A434"), "unexpected build")
    p = data["tables"]["PCPU"]["sram_khz"]
    check(p == data["tables"]["PCPU1"]["sram_khz"], "different P tables")
    check(
        len(p) == 20 and sorted(set(p)) == p and all(x % 1000 == 0 for x in p),
        "bad frequency table",
    )
    return tuple(x // 1000 for x in p)


@dataclass(frozen=True)
class Event:
    kind: str
    time: int
    receipt: int
    args: tuple[int, ...]


def parse(path, levels):
    events = []
    opened = closed = False
    start = finish = 0
    for row in path.read_text().splitlines():
        q = row.split()
        if not q or row.strip() in (
            "Kernel tracing is disabled",
            "Kernel buffer is not initialized",
        ):
            continue
        kind = q[0]
        if kind == "start":
            check(not opened and len(q) == 3 and q[2] == "0", "trace start")
            opened, start = True, ns(q[1])
            continue
        check(opened and not closed, "incomplete trace")
        if kind == "end":
            check(q[2:] == ["1", "0"], "trace invalid or unfinished")
            closed, finish = True, ns(q[1])
            continue
        check(
            kind in ("state", "decision", "selection", "online", "offline", "desired"),
            f"lost or unrecognized event {kind}",
        )
        item = Event(kind, ns(q[1]), ns(q[2]), tuple(map(int, q[3:])))
        check(item.time <= item.receipt, "negative delay")
        if events:
            check(
                item.time >= events[-1].time and item.receipt >= events[-1].receipt,
                "out of order",
            )
        if kind in ("decision", "selection"):
            check(
                len(item.args) == 4
                and item.args[0] in (0, 1)
                and all(x in levels for x in item.args[1:]),
                "unexpected selection",
            )
        else:
            check(len(item.args) == 2, "malformed event")
        events.append(item)
    check(
        closed and events and start <= events[0].time <= events[-1].receipt <= finish,
        "trace boundary",
    )
    return events, start, finish


def distribution(durations):
    if not durations:
        return None
    return {
        "count": len(durations),
        "low": min(durations),
        "median": median(durations),
        "high": max(durations),
    }


def power_edges(events):
    # desired = new/previous cluster masks. Track each bit separately. Do not
    # assign a stale intention when a new intention supersedes it.
    mask = goal = None
    pending = {}
    links = []
    for x in events:
        if x.kind == "desired":
            new, old = x.args
            check(0 <= new < 8 and 0 <= old < 8 and new != old, "invalid target")
            check(goal is None or old == goal, "missing target change")
            for i in range(3):
                if (new ^ old) & (1 << i):
                    pending[i] = x
            goal = new
        elif x.kind in ("online", "offline"):
            i, new = x.args
            check(i in range(3) and new in range(8), "bad mask")
            check(bool(new & (1 << i)) == (x.kind == "online"), "mask polarity")
            check(mask is None or mask ^ new == 1 << i, "unexpected cluster transition")
            mask = new
            req = pending.pop(i, None)
            if req and (req.args[0] ^ mask) & (1 << i):
                req = None
            links.append((i, req, x))
    return links


def summarize(events, levels, cluster, links):
    physical = cluster + 1
    bit = 1 << physical
    domain = P_DOMAINS[cluster]
    pairs, unpaired = [], []
    selected, offline_selected, offline_decisions = [], [], []
    mask = pending = None
    state_count = off_states = 0
    for e in events:
        if e.kind in ("online", "offline"):
            mask = e.args[1]
            if e.args[0] == physical and pending is not None:
                unpaired.append(pending)
                pending = None
        if e.kind == "state" and e.args[0] == domain:
            check(0 <= e.args[1] < len(levels), "state index")
            if pending is not None:
                unpaired.append(pending)
            state_count += 1
            if mask is not None and not mask & bit:
                off_states += 1
            pending = e
        if e.kind not in ("decision", "selection") or e.args[0] != cluster:
            continue
        offline = mask is not None and not mask & bit
        if e.kind == "selection":
            selected.append(e)
            if offline:
                offline_selected.append(e)
            continue
        if offline:
            offline_decisions.append(e)
        if pending is not None:
            # One to one, same frequency, same cluster. The actual observed
            # maximum is reported separately from this association cutoff.
            if (
                levels[pending.args[1]] == e.args[3]
                and e.time - pending.time <= 100_000
            ):
                pairs.append((pending, e))
            else:
                unpaired.append(pending)
            pending = None
    if pending:
        unpaired.append(pending)
    downs = [(r, e) for i, r, e in links if i == physical and e.kind == "offline"]
    paired = [(r, e) for r, e in downs if r is not None]
    intervals, begin = [], None
    for i, _, x in links:
        if i != physical:
            continue
        if x.kind == "offline":
            begin = x
        elif begin is not None:
            intervals.append((begin, x))
            begin = None
    return {
        "offline": len(downs),
        "matched_down": len(paired),
        "notification_after_offline": sum(r.receipt > e.time for r, e in paired),
        "desired_to_offline_ns": distribution([e.time - r.time for r, e in paired]),
        "offline_intervals": len(intervals),
        "online_before_offline_receipt": sum(a.receipt > b.time for a, b in intervals),
        "selections": len(selected),
        "mismatch_min": sum(x.args[3] != min(x.args[1:3]) for x in selected),
        "selections_while_offline": dict(Counter(x.args[3] for x in offline_selected)),
        "decisions_while_offline": len(offline_decisions),
        "pmgr_states": state_count,
        "pmgr_while_offline": off_states,
        "state_to_decision_ns": distribution([b.time - a.time for a, b in pairs]),
        "unmatched_states": len(unpaired),
        "clpc_receipt_delay_ns": distribution([s.receipt - s.time for s in selected]),
    }


def high_span(samples, cluster, cap):
    # The counter is read between before/end. Use the intersection guaranteed
    # by the two outer timestamps, excluding IDLE, DOWN and ambiguous windows.
    longest, anchor = 0, None
    for prev, cur in itertools.pairwise(samples):
        d = cur[cluster]
        ticks = d["ticksByMHz"]
        if not (
            ticks
            and not d["idleTicks"]
            and not d["downTicks"]
            and all(n > 0 and int(f) > cap for f, n in ticks.items())
        ):
            anchor = None
            continue
        if anchor is None:
            anchor = ns(prev["end"])
        longest = max(longest, ns(cur["before"]) - anchor)
    return longest


def gate_intervals(events, samples, cap, strict=True):
    """Half-open intervals whose simulated result cannot change in between.

    Information available to a client is indexed strictly by receipt time.
    The independent kernel-time history is used only for scoring afterwards.
    No candidate is retained across a missing sample or offline event.
    """
    begin, end = ns(samples[0]["start"]), ns(samples[-1]["end"])
    cuts = {begin, end}
    for x in events:
        if x.kind in ("selection", "online", "offline", "desired"):
            cuts.update((x.time, x.receipt, x.time + EVENT_AGE))
    for s in samples:
        cuts.update((ns(s["end"]), ns(s["end"]) + SAMPLE_AGE))
    times = sorted(t for t in cuts if begin <= t <= end)
    j = k = sample_idx = 0
    mask = requested = truth = None
    since_online = [None, None]
    delivered, native = [None, None], [None, None]
    for now, stop in itertools.pairwise(times):
        while j < len(events) and events[j].receipt <= now:
            e = events[j]
            j += 1
            if e.kind in ("online", "offline"):
                mask = e.args[1]
                if e.args[0] in (1, 2):
                    i = e.args[0] - 1
                    since_online[i] = e.time if e.kind == "online" else None
                    delivered[i] = None
            elif e.kind == "desired":
                requested = e.args[0]
            elif e.kind == "selection":
                delivered[e.args[0]] = e
        while sample_idx < len(samples) and ns(samples[sample_idx]["end"]) <= now:
            sample_idx += 1
        if not sample_idx or mask != 7 or requested != 7:
            continue
        s = samples[sample_idx - 1]
        if strict and (
            not s["ok"]
            or s["validSensors"] != 112
            or now - ns(s["end"]) >= SAMPLE_AGE
            or any(s[c]["downTicks"] or not s[c]["ticksByMHz"] for c in ("P0", "P1"))
        ):
            continue
        if any(
            v is None or u is None or v.time < u or now - v.time >= EVENT_AGE
            for v, u in zip(delivered, since_online)
        ):
            continue
        targets = tuple(min(cap, v.args[3]) for v in delivered)
        while k < len(events) and events[k].time <= now:
            e = events[k]
            k += 1
            if e.kind in ("online", "offline"):
                truth = e.args[1]
                if e.args[0] in (1, 2):
                    native[e.args[0] - 1] = None
            elif e.kind == "selection":
                native[e.args[0]] = e.args[3]
        if truth != 7:
            outcome = "offline"
        elif any(n is not None and t > n for t, n in zip(targets, native)):
            outcome = "higher"
        elif None in native:
            outcome = "unknown"
        else:
            outcome = "within"
        yield now, stop, outcome, targets, tuple(native)


def cadence(intervals, begin, period_ns):
    """Exact minimum and maximum counts for all integer-ns polling offsets.

    Divide each interval into full periods and residual arcs on a circle.
    The number of poll instants in it only changes at an arc endpoint.
    """
    check(period_ns > 0, "invalid period")
    base = 0
    changes = Counter({0: 0})
    for start, end in intervals:
        check(end > start >= begin, "invalid interval")
        full, remainder = divmod(end - start, period_ns)
        base += full
        if not remainder:
            continue
        left, right = (start - begin) % period_ns, (end - begin) % period_ns
        if right < left:
            base += 1
        changes[left] += 1
        changes[right] -= 1
    count = base
    result = []
    for offset in sorted(changes):
        count += changes[offset]
        result.append(count)
    return {"aligned": result[0], "minimum": min(result), "maximum": max(result)}


def corroborate(events, intervals, levels):
    """Intersect 'higher' counterexamples with matching latest PMGR records.

    A PMGR report can corroborate an earlier transition but cannot certify that
    the clock remained there at any single instant. Clear it on every power edge.
    """
    effective = [
        e
        for e in events
        if e.kind in ("online", "offline")
        or (e.kind == "state" and e.args[0] in P_DOMAINS)
    ]
    pmgr = [None, None]
    idx = 0
    for start, stop, kind, target, native in intervals:
        if kind != "higher":
            continue
        t = start
        while t < stop:
            while idx < len(effective) and effective[idx].time <= t:
                e = effective[idx]
                idx += 1
                if e.kind == "state":
                    pmgr[P_DOMAINS.index(e.args[0])] = levels[e.args[1]]
                elif e.args[0] in (1, 2):
                    pmgr[e.args[0] - 1] = None
            end = min(stop, effective[idx].time) if idx < len(effective) else stop
            if any(
                n is not None and n == p and n < q
                for p, n, q in zip(pmgr, native, target)
            ):
                yield t, end, "pmgr_match", target, native
            t = end


def audit_gate(events, samples, cap, levels, strict=True):
    intervals = list(gate_intervals(events, samples, cap, strict))
    begin = ns(samples[0]["start"])
    summary = {}
    confirmed = list(corroborate(events, intervals, levels))
    for name in ("all", "offline", "higher", "unknown", "pmgr_match"):
        pool = confirmed if name == "pmgr_match" else intervals
        part = [(a, b) for a, b, r, _, _ in pool if name == "all" or name == r]
        summary[name] = {
            "duration_ns": sum(b - a for a, b in part),
            "cadence_ms": {
                ms: cadence(part, begin, ms * 1_000_000)
                for ms in (1, 5, 10, 20, 50, 100)
            },
        }
        if part and name != "all":
            a, b, _, targets, latest = next(v for v in pool if v[2] == name)
            summary[name]["example"] = {
                "start_ns": a,
                "stop_ns": b,
                "hypothetical": targets,
                "latest_selection": latest,
            }
    return summary


def validate_samples(samples, start, finish, levels):
    check(
        len(samples) > 1
        and start <= ns(samples[0]["start"]) < ns(samples[-1]["end"]) <= finish,
        "missing or unsynchronized telemetry",
    )
    prev = start
    for s in samples:
        check(prev <= ns(s["before"]) <= ns(s["end"]), "sample order")
        prev = ns(s["end"])
        check(
            s["ok"]
            and all(s.get(k) in (None, 0) for k in ("P0Fixed", "P1Fixed", "EFixed")),
            "unexpected fixed request or rejected sample",
        )
        for c in ("P0", "P1"):
            d = s[c]
            times = [d["downTicks"], d["idleTicks"], *d["ticksByMHz"].values()]
            check(
                all(type(x) is int and x >= 0 for x in times) and sum(times) > 0,
                "invalid residence",
            )
            check(all(int(x) in levels for x in d["ticksByMHz"]), "unknown frequency")
        check(min(s["fan0RPM"], s["fan1RPM"]) >= 0, "bad fan reading")


def report(directory, fixture):
    levels = table(fixture)
    events, start, finish = parse(directory / "events.log", levels)
    links = power_edges(events)
    samples = [
        json.loads(x) for x in (directory / "residency.jsonl").read_text().splitlines()
    ]
    validate_samples(samples, start, finish, levels)
    metrics = {
        c: summarize(events, levels, i, links) for i, c in enumerate(("P0", "P1"))
    }
    stats = {
        k: [min(s[k] for s in samples), max(s[k] for s in samples)]
        for k in (
            "fan0RPM",
            "fan1RPM",
            "batteryMaxC",
            "cpuVisiblePeakC",
            "thermal",
            "validSensors",
        )
    }
    return {
        "duration_ns": finish - start,
        "samples": len(samples),
        "sample_span_ns": ns(samples[-1]["end"]) - ns(samples[0]["start"]),
        "stats": stats,
        "clusters": metrics,
        "stock_uninterrupted_high_ns": {
            f: {k: high_span(samples, k, f) for k in ("P0", "P1")} for f in levels
        },
        "guarded": {f: audit_gate(events, samples, f, levels) for f in levels},
        "masks_only": audit_gate(events, samples, 3096, levels, strict=False),
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("fixture", type=Path)
    args = parser.parse_args()
    print(
        json.dumps(report(args.directory, args.fixture), ensure_ascii=False, indent=2)
    )
