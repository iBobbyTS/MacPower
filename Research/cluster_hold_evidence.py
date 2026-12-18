"""Audit the bracket around the scheduler's cluster-powerdown experiment."""

import json
from pathlib import Path

from .ceiling_deadline import load_case, score
from .ceiling_evidence import NS, P_DOMAINS, check, ns


def extract_hold(directory):
    lines = [s.split() for s in (directory / "audit.log").read_text().splitlines()]
    tags = (
        "initial",
        "trace_start",
        "acquire_begin",
        "enable_errno",
        "readback",
        "restore_begin",
        "restore_errno",
        "released",
        "trace_stop",
        "final",
        "exit",
    )
    check(tuple(x[1] for x in lines) == tags, "unexpected experimental sequence")
    at, values = {k: ns(t) for t, k, v in lines}, {k: int(v) for t, k, v in lines}
    check(
        all(
            values[k] == (1 if k in ("readback", "restore_begin") else 0)
            for k in tags[:-1]
        ),
        "unconfirmed state or release",
    )
    check(list(at.values()) == sorted(at.values()), "unordered bracket")
    check(values["exit"] in (0, 22), "incomplete experiment")
    return at, values


def summarize_hold(directory, fixture):
    at, values = extract_hold(directory)
    data = load_case(directory, fixture)
    events, samples, levels = data
    check(
        len(samples) > 1 and ns(samples[-1]["end"]) > at["released"],
        "no recovery samples",
    )
    # The 22 observed in the first run means the sampler's heartbeat ended.
    # Accept it only if independently verified to be after recovery.
    check(int((directory / "residency.exit").read_text()) == 0, "sampler failed")
    check(
        values["exit"] == 0
        or at["released"] < ns(samples[-1]["end"]) < at["trace_stop"],
        "heartbeat gap during hold",
    )
    check(
        (directory / "health").read_bytes() == b"H" * len(samples), "unhealthy samples"
    )
    frames = []
    for name, a, b in (
        ("before", ns(samples[0]["start"]), at["acquire_begin"]),
        ("held", at["readback"], at["restore_begin"]),
        ("released", at["released"], ns(samples[-1]["end"])),
    ):
        series = [v for v in events if a <= v.time < b]
        rows = [
            s
            for j, s in enumerate(samples)
            if j and ns(samples[j - 1]["before"]) >= a and ns(s["end"]) < b
        ]
        check(rows and series, "missing control interval")
        report = {
            "stage": name,
            "duration_ns": b - a,
            "windows": len(rows),
            "cpu_peak_c": max(r["cpuVisiblePeakC"] for r in rows),
            "max_thermal": max(r["thermal"] for r in rows),
            "max_battery_c": max(r["batteryMaxC"] for r in rows),
            "fan_max_rpm": [max(r[k] for r in rows) for k in ("fan0RPM", "fan1RPM")],
            "temperature_samples_complete": sum(r["validSensors"] == 112 for r in rows),
        }
        for i, key in enumerate(("P0", "P1")):
            bit = 2 << i
            offline = [v for v in series if v.kind == "offline" and v.args[0] == i + 1]
            report[key] = {
                "down_requests": sum(
                    v.kind == "desired"
                    and v.args[1] & bit != 0
                    and v.args[0] & bit == 0
                    for v in series
                ),
                "offline": len(offline),
                "first_offline_ns": offline[0].time - a if offline else None,
                "down_windows": sum(s[key]["downTicks"] > 0 for s in rows),
                "down_ms": sum(s[key]["downTicks"] for s in rows) / 24000,
                "idle_ms": sum(s[key]["idleTicks"] for s in rows) / 24000,
                "pmgr_mhz": sorted(
                    {
                        levels[v.args[1]]
                        for v in series
                        if v.kind == "state" and v.args[0] == P_DOMAINS[i]
                    }
                ),
            }
        frames.append(report)
    return {
        "bracket": frames,
        "exit": values["exit"],
        "readback_s": at["readback"] / NS,
        "restore_begin_s": at["restore_begin"] / NS,
        "scenarios": {
            gate: {
                f: score(
                    *data, f, gate=gate, begin=at["readback"], end=at["restore_begin"]
                )
                for f in (3096, 3756)
            }
            for gate in ("paired", "independent", "track")
        },
    }


if __name__ == "__main__":
    import sys

    print(json.dumps(summarize_hold(Path(sys.argv[1]), Path(sys.argv[2])), indent=2))
