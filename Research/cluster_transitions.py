"""Read-only analysis. A hypothetical target is never sent to the system."""
import csv
import json
import math
import statistics
import sys
from pathlib import Path


def state(cluster):
    if not isinstance(cluster, dict):
        return "unknown"
    ticks = cluster.get("ticksByMHz")
    if not isinstance(ticks, dict):
        return "unknown"
    down, idle = cluster.get("downTicks"), cluster.get("idleTicks")
    if any(type(n) is not int or n < 0 for n in [down, idle, *ticks.values()]):
        return "unknown"
    if down:
        return "down"
    if not sum(ticks.values()):
        return "idle" if idle else "unknown"
    return "active"


def shadow(sample, choices, now):
    # Even valid past data cannot keep a power domain online during a write.
    if not sample or sample.get("ok") is not True or sample.get("validSensors") != 112:
        return None
    if not 0 <= now - sample["end"] < .15:
        return None
    if any(state(sample.get(k)) != "active" for k in ("P0", "P1")):
        return None
    if len(choices) != 2 or any(not v or not 0 <= now-v[0] < .88 for v in choices):
        return None
    return tuple(min(3096, v[1]) for v in choices)


def replay(samples, events):
    if not events:
        raise ValueError("missing events")
    pending = iter(sorted(events, key=lambda e: e[1]))
    event = next(pending, None)
    last = [None, None]
    j = 0
    start = samples[0]["start"]
    for n in range(math.ceil((samples[-1]["end"]-start)*100)):
        t = start+n*.01
        while event and event[1] <= t:
            stamp, received, i, mhz = event
            if not last[i] or stamp > last[i][0]:
                last[i] = stamp, mhz
            event = next(pending, None)
        while j < len(samples) and samples[j]["end"] <= t:
            j += 1
        result = shadow(samples[j-1] if j else None, last, t)
        yield (t, j-1, *(v[1] if v else None for v in last), *(result or (None,None)))


def analyze(path, event_path=None):
    samples = [json.loads(line) for line in path.read_text().splitlines()]
    assert all(s["ok"] and all(not s.get(k) for k in ("P0Fixed","P1Fixed","EFixed")) for s in samples)
    assert all(a["end"] < b["before"] for a,b in zip(samples,samples[1:]))
    print(path.name, len(samples))
    for k in ("fan0RPM","fan1RPM","cpuVisiblePeakC","batteryMaxC","validSensors","thermal"):
        print(k, min(s[k] for s in samples), max(s[k] for s in samples))
    rows = []
    for j,load in enumerate((0,1,4,8,0,0,1,4,8,0,0)):
        part = [s for s in samples if s["phase"] == j]
        assert len(part)>2 and all(s["workers"] == load for s in part)
        group = part[1:]  # discard the window straddling the load transition
        def avg(key):
            return round(sum(s[key]*s["energyWindowS"] for s in group)/sum(s["energyWindowS"] for s in group),2)
        row = [j,load,len(group),avg("cpuW"),avg("systemW"),round(max(s["cpuVisiblePeakC"] for s in group),1)]
        for key in ("P0","P1"):
            data=[s[key] for s in group]
            assert all(state(v)!="unknown" for v in data)
            total=sum(sum(v["ticksByMHz"].values()) for v in data)
            num=sum(sum(int(f)*n for f,n in v["ticksByMHz"].items()) for v in data)
            down=sum(v["downTicks"] for v in data)
            idle=sum(v["idleTicks"] for v in data)
            row.extend([round(num/total) if total else None,round(100*down/(total+down+idle),2),sum(state(v)=="down" for v in data)])
        rows.append(row)
        print(*row)
    with path.with_suffix(".csv").open("w",newline="") as out:
        w=csv.writer(out)
        w.writerow("phase threads windows CPU_W PSTR_W peak_C P0_MHz P0_down_pct P0_down_windows P1_MHz P1_down_pct P1_down_windows".split())
        w.writerows(rows)
    for key in ("P0","P1"):
        transitions=[(b["phase"],round((b["end"]-b["start"])*1000,2),round(a[key]["active"],4)) for a,b in zip(samples,samples[1:]) if state(a[key])=="active" and state(b[key])=="down"]
        print(key,"active to DOWN",transitions[:12])
    if event_path:
        lines=event_path.read_text().splitlines()
        assert any(x.startswith("end ") and x.endswith(" 1 0") for x in lines)
        events=[(float(x[1]),float(x[2]),int(x[3]),int(x[6])) for x in map(str.split,lines) if x and x[0]=="event"]
        print("events",len(events),"median ms",statistics.median((b-a)*1000 for a,b,_,_ in events))
        decisions=list(replay(samples,events))
        with path.with_suffix(".shadow.csv").open("w",newline="") as out:
            w=csv.writer(out)
            w.writerow("time sample chosen0 chosen1 simulated0 simulated1".split())
            w.writerows(decisions)
        print("ticks",len(decisions),"eligible",sum(x[4] is not None for x in decisions))
        for i in range(2):
            print(i,sorted(set(x[4+i] for x in decisions if x[4+i])))
        print("next window DOWN after candidate",sum(1 for x in decisions if x[4] and x[1]+1<len(samples) and any(state(samples[x[1]+1][k])=="down" for k in ("P0","P1"))))


if __name__=="__main__":
    analyze(*map(Path,sys.argv[1:]))
