"""Check the guarded short session after it has ended. No live control functions."""

from __future__ import annotations

import argparse
import json
from collections import Counter
from itertools import pairwise
from pathlib import Path

from .ceiling_deadline import Run
from .ceiling_evidence import NS, P_DOMAINS, check, ns, parse, power_edges, table


def read_session(directory, fixture):
    levels = table(fixture)
    events, start, end = parse(directory / "events.log", levels)
    power_edges(events)
    samples = [
        json.loads(x) for x in (directory / "residency.jsonl").read_text().splitlines()
    ]
    check(
        start <= ns(samples[0]["before"]) < ns(samples[-1]["end"]),
        "bad trace alignment",
    )
    check(
        end >= ns(samples[-1]["end"]) or ns(samples[-1]["end"]) - end < 4 * NS,
        "unexpected trailing samples",
    )
    check(all(x.get("EFixed") in (None, 0) for x in samples), "E request changed")
    for x in samples:
        for k in ("P0", "P1"):
            d = x[k]
            check(
                all(
                    int(z) in levels and type(n) is int and n > 0
                    for z, n in d["ticksByMHz"].items()
                ),
                "unknown residence frequency",
            )
            check(min(d["idleTicks"], d["downTicks"]) >= 0, "negative counter")
    rows = [
        x.split()
        for x in (directory / "audit.log").read_text().splitlines()
        if x.strip()
    ]
    tags = {r[1]: (ns(r[0]), int(r[2])) for r in rows if len(r) == 3}
    return levels, events, samples, rows, tags


def last_at(changes, t):
    from bisect import bisect_right

    idx = bisect_right(changes, (t, 10**10))
    return changes[idx - 1][1] if idx else None


def within(changes, a, b):
    first = last_at(changes, a)
    if first is None:
        return None
    return min([first] + [value for t, value in changes if a < t <= b])


def longest_mismatch(a, b, commands, native, cap):
    cuts = {a, b}
    for samples in (commands, native):
        cuts.update(t for t, _ in samples if a < t < b)
    runs = {
        name: Run()
        for name in ("high", "low", "unknown", "above_cap", "above_hardware")
    }
    for u, v in pairwise(sorted(cuts)):
        p = last_at(commands, u)
        q = last_at(native, u)
        if p is None or q is None:
            runs["unknown"].add(u, v)
            continue
        if p > min(q, cap):
            runs["high"].add(u, v)
        if p < min(q, cap):
            runs["low"].add(u, v)
        if p > cap:
            runs["above_cap"].add(u, v)
        if p > 4512:
            runs["above_hardware"].add(u, v)
    return {k: r.report() for k, r in runs.items()}


def residence(samples, a, b, key, native, cap):
    # Each qualifying sample contains a witness between these two timestamps.
    # Its position may be anywhere in the interval. Never count idle as a match.
    witnesses = [(a, a)]
    cap_witnesses = [(a, a)]
    ticks = Counter()
    windows = 0
    for prev, s in pairwise(samples):
        left = ns(prev["before"])
        right = ns(s["end"])
        if left < a or right > b:
            continue
        windows += 1
        history = {int(f): n for f, n in s[key]["ticksByMHz"].items() if n}
        ticks.update(history)
        threshold = within(native, left, right)
        if not history:
            continue
        if min(history) <= cap:
            cap_witnesses.append((left, right))
        if threshold is not None and min(history) <= min(threshold, cap):
            witnesses.append((left, right))

    def bound(items):
        items = items + [(b, b)]
        return max(y[1] - x[0] for x, y in pairwise(items))

    return {
        "windows": windows,
        "ticks": dict(sorted(ticks.items())),
        "high_ticks": sum(n for f, n in ticks.items() if f > cap),
        "floor_witnesses": len(witnesses) - 1,
        "bound_ns": bound(witnesses),
        "cap_bound_ns": bound(cap_witnesses),
    }


def evaluate(directory, fixture):
    levels, events, samples, rows, tags = read_session(directory, fixture)
    check(all(s["ok"] for s in samples), "invalid telemetry")
    check(
        all(ns(u["end"]) < ns(v["before"]) for u, v in pairwise(samples)),
        "telemetry order",
    )
    check(all(ns(u[0]) <= ns(v[0]) for u, v in pairwise(rows)), "audit order")
    check(
        all(
            tags[k][1] == 0
            for k in (
                "initial",
                "enable_errno",
                "restore_errno",
                "released",
                "final",
                "exit",
                "p0_clear",
                "p1_clear",
                "stop_reason",
            )
        ),
        "failed cleanup",
    )
    check(
        tags["readback"][1] == 1
        and tags["restore_begin"][1] == 1
        and tags["online_mask"][1] == 7,
        "hold not verified",
    )
    caps = [(ns(r[0]), int(r[2])) for r in rows if r[1] == "cap"]
    check([q for _, q in caps] == [3096, 3756], "incomplete control")
    started = caps[0][0]
    stopped = tags["control_end"][0]
    held = tags["readback"][0]
    release = tags["restore_begin"][0]
    check(
        held
        < started
        < caps[1][0]
        < stopped
        < tags["p0_clear"][0]
        <= tags["p1_clear"][0]
        < release
        < tags["released"][0],
        "lifecycle",
    )
    check(
        started >= ns(samples[0]["start"])
        and stopped <= ns(samples[-1]["end"])
        and held >= events[0].time
        and release <= events[-1].time,
        "missing control time",
    )
    check(
        not any(e.kind == "offline" and held <= e.time <= release for e in events),
        "offline while held",
    )
    plans = [r for r in rows if r[1] == "plan"]
    acks = [r for r in rows if r[1] == "ack"]
    check(len(plans) == len(acks) > 2, "missing acknowledgement")
    check(
        {int(x[2]) for x in acks if int(x[3]) == 0} == {0, 1},
        "missing explicit release",
    )
    previous = [None, None]
    for plan, ack in zip(plans, acks):
        cluster, prior, request, cap, source, status, mask = map(int, plan[2:])
        check(
            held < ns(plan[0]) <= ns(ack[6]) <= ns(ack[0]) < release,
            "write outside hold",
        )
        check(
            cluster in (0, 1)
            and int(ack[2]) == cluster
            and int(ack[3]) == request
            and int(ack[4]) == 0
            and int(ack[5]) == request
            and int(ack[7 + cluster]) == request
            and int(ack[9]) in (-1, 0),
            "wrong readback",
        )
        check(
            prior in (-1, 0)
            if previous[cluster] is None
            else prior == previous[cluster],
            "unexplained external request",
        )
        previous[cluster] = request
        check(status == 1 and mask == 7, "unexpected power state")
        if request:
            check(
                source in levels
                and request == min(source, cap)
                and cap == last_at(caps, ns(plan[0])),
                "wrong target",
            )
        else:
            check(ns(plan[0]) >= stopped, "mid-session release")
    valid = [x for x in samples if started <= ns(x["end"]) <= stopped]
    check(
        valid and all(s["validSensors"] == 112 and not s["thermal"] for s in valid),
        "sensor coverage",
    )
    check(
        all(s[k]["downTicks"] == 0 for s in valid for k in ("P0", "P1")),
        "down residency while active",
    )
    stats = {
        k: [min(s[k] for s in valid), max(s[k] for s in valid)]
        for k in (
            "cpuVisiblePeakC",
            "cpuMeanC",
            "batteryMaxC",
            "fan0RPM",
            "fan1RPM",
            "thermal",
        )
    }
    summary = {
        "control_ns": stopped - started,
        "held_ns": release - held,
        "samples": len(valid),
        "stats": stats,
        "writes": len(plans),
        "phases": [],
    }
    for (a, cap), b in zip(caps, [caps[1][0], stopped]):
        part = {"cap": cap, "duration_ns": b - a}
        for i, key in enumerate(("P0", "P1")):
            native = [
                (e.time, e.args[-1])
                for e in events
                if e.kind == "selection" and e.args[0] == i and e.time >= held
            ]
            states = [
                (e.time, levels[e.args[1]])
                for e in events
                if e.kind == "state" and e.args[0] == P_DOMAINS[i] and e.time >= held
            ]
            commands = [(ns(row[0]), int(row[3])) for row in acks if int(row[2]) == i]
            check(last_at(native, a) is not None, "no initial reference")
            part[key] = {
                "ack": longest_mismatch(a, b, commands, native, cap),
                "pmgr": longest_mismatch(a, b, states, native, cap),
                "frequency": residence(samples, a, b, key, native, cap),
                "changes": sum(a <= t < b for t, f in commands),
                "states": sum(a <= t < b for t, f in states),
                "selections": sum(a <= t < b for t, f in native),
            }
        summary["phases"].append(part)
    return summary


def supplementary(samples, a, b, key, native, caps, states, factor=1):
    """Only use this cross-check when 24 MHz residency units are confirmed.
    For each frequency f, time at f is bounded by time for which target < f
    if every active instant were high. A larger residency contradicts that.
    """
    witnesses = [(a, a)]
    exact = [(a, a)]
    matches = 0
    windows = 0
    unmatched = []
    for j, (prev, s) in enumerate(pairwise(samples)):
        left, right = ns(prev["before"]), ns(s["end"])
        if left < a or right > b:
            continue
        windows += 1
        d = s[key]
        freq = {int(f): n for f, n in d["ticksByMHz"].items() if n}
        if not freq:
            continue
        candidates = {last_at(states, left)} | {
            q for t, q in states if left < t <= right
        }
        if set(freq) - candidates:
            unmatched.append(j + 1)
        else:
            matches += 1
        lo = within(native, left, right)
        if lo is None:
            continue
        if min(freq) <= min(lo, within(caps, left, right)):
            exact.append((left, right))
        times = sorted(
            {left, right, *(t for t, _ in caps + native if left < t < right)}
        )
        for f in freq:
            ticks = sum(n for value, n in freq.items() if value <= f)
            possible = sum(
                v - u
                for u, v in pairwise(times)
                if min(last_at(native, u), last_at(caps, u)) < f
            )
            if ticks * NS > possible * 24000000 * factor:
                witnesses.append((left, right))
                break

    def bound(w):
        return max(v[1] - u[0] for u, v in pairwise(w + [(b, b)]))

    return {
        "windows": windows,
        "nonempty_matched": matches,
        "unmatched": unmatched,
        "no_rate_bound_ns": bound(exact),
        "rate_bound_ns": bound(witnesses),
        "rate_multiplier": factor,
    }


def full_timeline(levels, ev, s, rows, tags):
    caps = [(ns(x[0]), int(x[2])) for x in rows if x[1] == "cap"]
    a = caps[0][0]
    b = tags["control_end"][0]
    h = tags["readback"][0]
    l = tags["restore_begin"][0]
    acks = [r for r in rows if r[1] == "ack" and int(r[3])]
    held = [e for e in ev if h <= e.time < l]
    check(
        not any(e.kind in ("online", "offline") for e in held),
        "cluster transition in protected interval",
    )
    reported = [e for e in ev if e.kind == "selection" and a <= e.time < b]
    check(
        all(e.args[3] == min(e.args[1:3]) for e in reported),
        "CLPC selection inconsistent",
    )
    check(
        acks and all(e.args[2] == levels[-1] for e in reported), "native limit changed"
    )
    drop_intents = [e for e in held if e.kind == "desired" and e.args[1] & ~e.args[0]]
    actual = {}
    native = {}
    results = {}
    cuts = {a, b, caps[1][0]}
    for i, key in enumerate(("P0", "P1")):
        n = [
            (e.time, e.args[-1])
            for e in ev
            if e.kind == "selection" and e.args[0] == i and e.time >= h
        ]
        states = [
            (e.time, levels[e.args[1]])
            for e in ev
            if e.kind == "state" and e.args[0] == P_DOMAINS[i] and e.time >= h
        ]
        native[key] = n
        actual[key] = states
        check(
            last_at(n, a) is not None and last_at(states, a) is not None,
            "missing state before start",
        )
        observed = [(timestamp, f) for timestamp, f in states if a <= timestamp < b]
        calls = [x for x in acks if int(x[2]) == i]
        check(
            len(calls) == len(observed)
            and all(
                ns(x[6]) <= timestamp <= ns(x[0]) and f == int(x[3])
                for x, (timestamp, f) in zip(calls, observed)
            ),
            "PMGR trace inconsistent with writes",
        )
        for line in rows:
            if line[1] != "sample" or int(line[2]) != i:
                continue
            cap, source, target = map(int, line[3:6])
            check(
                cap == last_at(caps, ns(line[0])) and target == min(source, cap),
                "invalid controller sample",
            )
            check((ns(line[6]), source) in n, "input absent from trace")
        check(
            all(
                not d[key]["downTicks"]
                for prev, d in pairwise(s)
                if ns(prev["before"]) >= h and ns(d["end"]) <= l
            ),
            "down ticks while held",
        )
        clear = next(
            ns(r[0]) for r in rows if r[1] == "ack" and int(r[2]) == i and r[3] == "0"
        )
        changed = next(
            (timestamp for timestamp, f in states if timestamp > clear), None
        )
        post = next(
            (
                e.time
                for e in ev
                if e.time > l and e.kind == "offline" and e.args[0] == 1 + i
            ),
            None,
        )
        record = supplementary(s, a, b, key, n, caps, states, 1)
        check(not record["unmatched"], "residency inconsistent with PMGR")
        record["first_state_after_clear_ns"] = (
            None if changed is None else changed - clear
        )
        record["first_offline_after_restore_ns"] = None if post is None else post - l
        record["demand_at_clear"] = last_at(n, clear)
        record["last_state_at_clear"] = last_at(states, clear)
        record["high"] = Run()
        record["low"] = Run()
        results[key] = record
        cuts.update(t for t, _ in n + states if a < t < b)
    across = Run()
    cap_excess = Run()
    max_value = 0
    for left, right in pairwise(sorted(cuts)):
        either = False
        for k in ("P0", "P1"):
            p = last_at(actual[k], left)
            goal = min(last_at(caps, left), last_at(native[k], left))
            max_value = max(max_value, p)
            if p > goal:
                results[k]["high"].add(left, right)
                either = True
            if p < goal:
                results[k]["low"].add(left, right)
        if either:
            across.add(left, right)
        if max(last_at(q, left) for q in actual.values()) > last_at(caps, left):
            cap_excess.add(left, right)
    for entry in results.values():
        for f in ("high", "low"):
            entry[f] = entry[f].report()
    results.update(
        either_high=across.report(),
        above_software_cap=cap_excess.report(),
        max_pmgr_mhz=max_value,
        down_intents=len(drop_intents),
        pmgr_confirmed_changes=len(acks),
        observed_within_deadline=across.longest <= NS
        and max_value <= levels[-1]
        and all(results[k]["no_rate_bound_ns"] <= NS for k in ("P0", "P1")),
    )
    return results


def run(directory, fixture):
    report = evaluate(directory, fixture)
    report["whole"] = full_timeline(*read_session(directory, fixture))
    after = list(
        map(json.loads, (directory / "recovery.jsonl").read_text().splitlines())
    )
    check(
        len(after) >= 8
        and all(
            s.get("P0Fixed") == 0
            and s.get("P1Fixed") == 0
            and s.get("EFixed") in (None, 0)
            for s in after
        ),
        "independent recovery failed",
    )
    report["recovery_samples"] = len(after)
    for key in ("P0", "P1"):
        frequencies = sorted({int(f) for s in after for f in s[key]["ticksByMHz"]})
        check(len(frequencies) > 1, "autonomous variation unconfirmed")
        report[key + "_after"] = frequencies
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("fixture", type=Path)
    args = parser.parse_args()
    print(json.dumps(run(args.directory, args.fixture), indent=2))
