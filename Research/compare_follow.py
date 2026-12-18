"""Compare stale plan cancellation strategies in the recorded session only."""

import csv
from pathlib import Path
from statistics import median

from .guarded_follow_evidence import (
    P_DOMAINS,
    last_at,
    longest_mismatch,
    ns,
    read_session,
)


def replay(directory, fixture):
    levels, events, _, rows, tags = read_session(directory, fixture)
    caps = [(ns(r[0]), int(r[2])) for r in rows if r[1] == "cap"]
    a = caps[0][0]
    b = tags["control_end"][0]
    merged = []
    for i in (0, 1):
        source = [
            (e.time, e.args[3])
            for e in events
            if e.kind == "selection" and e.args[0] == i
        ]
        received = [
            (e.receipt, e.args[3])
            for e in events
            if e.kind == "selection" and e.args[0] == i
        ]
        physical = [
            (e.time, levels[e.args[1]])
            for e in events
            if e.kind == "state" and e.args[0] == P_DOMAINS[i]
        ]
        commands = [x for x in rows if x[1] == "sample" and int(x[2]) == i]
        plans = [x for x in rows if x[1] == "plan" and int(x[2]) == i and int(x[4])]
        acks = [x for x in rows if x[1] == "ack" and int(x[2]) == i and int(x[3])]
        times = {}
        for plan, ack in zip(plans, acks, strict=True):
            written = next(t for t, q in physical if ns(ack[6]) <= t <= ns(ack[0]))
            sample = next(v for v in reversed(commands) if ns(v[0]) <= ns(plan[0]))
            times[ns(sample[0])] = (ns(ack[6]), written)
        typical = int(median(t - q for q, (t, u) in times.items()))
        dispatch = int(median(u - t for t, u in times.values()))
        for method in ("observed", "cancel_raise", "cancel_change"):
            held = None
            switches = [(a, last_at(physical, a))]
            cancelled = wrong = high = stale_before = 0
            for row in commands:
                now = ns(row[0])
                cap = int(row[3])
                desired = int(row[5])
                if desired == held:
                    continue
                before, write = times.get(
                    now, (now + typical, now + typical + dispatch)
                )
                current = min(cap, last_at(received, before))
                if (method == "cancel_raise" and desired > current) or (
                    method == "cancel_change" and desired != current
                ):
                    cancelled += 1
                    continue
                if write >= b:
                    continue
                goal = min(cap, last_at(source, write))
                wrong += int(desired != goal)
                high += int(desired > goal)
                stale_before += int(
                    desired != goal and desired != min(cap, last_at(source, now))
                )
                held = desired
                switches.append((write, held))
            if method == "observed" and switches[1:] != [
                (t, v) for t, v in physical if a <= t < b
            ]:
                raise ValueError("cannot reproduce measured transitions")
            # Compute whole-session runs independently across the cap boundary.
            goal_changes = sorted({a, caps[1][0], *(t for t, _ in source if a < t < b)})
            goals = [
                (t, min(last_at(source, t), last_at(caps, t))) for t in goal_changes
            ]
            actual = longest_mismatch(a, b, switches, goals, levels[-1])
            merged.append(
                {
                    "P": i,
                    "method": method,
                    "nonzero": len(switches) - 1,
                    "cancelled": cancelled,
                    "different_at_commit": wrong,
                    "above_at_commit": high,
                    "already_different_at_sample": stale_before,
                    "high_ms": actual["high"]["longest_ns"] / 1e6,
                    "low_ms": actual["low"]["longest_ns"] / 1e6,
                    "total_high_ms": actual["high"]["total_ns"] / 1e6,
                    "total_low_ms": actual["low"]["total_ns"] / 1e6,
                }
            )
    return merged


if __name__ == "__main__":
    import sys

    rows = replay(Path(sys.argv[1]), Path(sys.argv[2]))
    w = csv.DictWriter(sys.stdout, fieldnames=list(rows[0]))
    w.writeheader()
    w.writerows(rows)
