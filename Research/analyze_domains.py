"""离线复算 Mac16,5 本机 CPU / Metal 实验，无硬件访问或外部依赖。"""
import argparse
from collections import Counter, defaultdict
import csv
import gzip
import json
import math
from pathlib import Path
import statistics as stats


def read_evidence(folder):
    data = defaultdict(list)
    with gzip.open(folder / "samples.jsonl.gz", "rt", encoding="utf-8") as stream:
        for line in stream:
            row = json.loads(line)
            data[row["run"]].append(row)
    info = json.loads((folder / "runs.json").read_text(encoding="utf-8"))
    work = defaultdict(list)
    with (folder / "dispatches.csv").open(encoding="utf-8-sig") as source:
        for row in csv.DictReader(source):
            work[row["run"]].append((float(row["seconds"]), int(row["completed"])))
    return data, info, work


def verify(folder, data, info, work):
    if not __debug__:
        raise RuntimeError("请不要使用 -O，复核需要启用断言")
    assert set(data) == set(info)
    assert sum(len(rows) for rows in data.values()) == 1076
    audit = Counter()
    for name, rows in data.items():
        meta = info[name]
        assert len(rows) == meta["samples"]
        assert len(meta["table"]) == 16 and meta["table"][0] == 0
        assert rows[-1]["MaxGPUAbsolutePower"] == rows[-1]["PPMGPUPowerMax"] == 112899
        assert not rows[-1]["lowPower"]
        for i, s in enumerate(rows):
            assert s["index"] == i and 0.24 < s["domainWindowS"] < 0.31
            if i:
                assert abs(s["t"] - rows[i - 1]["t"] - s["domainWindowS"]) < 2e-8
            assert s["P0Fixed"] == s["P1Fixed"] == 0 and "EFixed" not in s
            assert s["source"] == "AC" and s["thermal"] == 0
            assert s["GPUMaxPower"] == 112899
            assert s["CLTMPerfMax"] == s["PPMPerfMax"] == 65536
            assert s["fan0RPM"] > 0 and s["fan1RPM"] > 0
            assert 0 <= s["gpuEnergyW"] < 150 and 0 < s["cpuW"] < 100
            assert 0 < s["systemW"] < 210 and 0 < s["packageW"] < 190
            assert abs(sum(s[k] for k in ("eDeltaMJ", "p0DeltaMJ", "p1DeltaMJ"))
                       - s["cpuDeltaMJ"]) <= 2
            for k in ("SysInst", "Sys100ms", "Sys1s"):
                assert set(s[k]) == {"0%"}
            assert (s["gpuSensorCount"] == 44) == ("gpuPeakC" in s)
            assert (s["validSensors"] == 112) == ("cpuPeakC" in s)
            audit["no_gpu_temperature"] += "gpuPeakC" not in s
            audit["no_cpu_temperature"] += "cpuPeakC" not in s
            assert len(s["coreActive"]) == 14
            for cluster in ("E", "P0", "P1"):
                ticks = s[cluster]["ticksByMHz"]
                if ticks:
                    f = sum(int(freq) * n for freq, n in ticks.items()) / sum(ticks.values())
                    assert math.isclose(f, s[cluster]["meanMHz"], abs_tol=1e-6)
            ticks = s["gpuTicks"]
            weight = sum(ticks.values()) - ticks.get("OFF", 0)
            if weight:
                f = sum(meta["table"][int(k[1:])] * t for k, t in ticks.items()
                        if k != "OFF") / weight
                assert math.isclose(f, s["gpuMeanMHz"], abs_tol=1e-6)
            assert math.isclose(s["gpuActive"], weight / sum(ticks.values()), abs_tol=1e-8)
            assert ("PWR_ZONE" in s["controlTicks"]) == bool(set(s["gpuCltmTicks"]) - {"NO_CLTM"})
            audit["power_zone_windows"] += "PWR_ZONE" in s["controlTicks"]
            audit["ppm_windows"] += "PPMTARGE" in s["controlTicks"]
            audit["energy_zero_with_activity"] += s["gpuActive"] > .5 and s["gpuEnergyW"] == 0
            tick = s["t"]
            if "capMW" in meta and meta["capSet"] + .05 <= tick <= meta["capReset"] - .05:
                assert s["MaxGPUAbsolutePower"] == meta["capMW"]
            elif "capMW" not in meta or tick > meta["verified"] or tick < meta["capSet"] - .05:
                assert s["MaxGPUAbsolutePower"] == 112899
        if "gpuEnd" in meta:
            points = work[name]
            assert math.isclose(meta["gpuEnd"], points[-1][0], abs_tol=1e-7)
            assert all(a[0] < b[0] and a[1] < b[1] for a, b in zip(points, points[1:]))
            assert meta["checksum"] == 18617.040414
    with (folder / "gpu-requests.csv").open(encoding="utf-8-sig") as file:
        events = list(csv.DictReader(file))
    for name in ("gpu-20", "gpu-32", "crossover"):
        logs = [r for r in events if r["run"] == name]
        assert [r["event"] for r in logs] == [
            "before", "request", "readback", "applied", "request", "restored_read", "verified"]
        target = info[name]["capMW"]
        assert logs[1]["detail"] == f"112899 -> {target} status=0x00000000"
        assert logs[4]["detail"] == f"{target} -> 112899 status=0x00000000"
        assert logs[2]["detail"].startswith(f"target={target} ")
        assert logs[-1]["detail"].startswith("target=112899 ")
    with (folder / "factory-e-selections.csv").open(encoding="utf-8-sig") as file:
        e = list(csv.DictReader(file))
    assert len(e) == 2376
    assert all(r["cluster"] == "E" and r["selected_MHz"] == r["demand_MHz"]
               and r["merged_limit_MHz"] == "2592" for r in e)
    dist = Counter(int(r["selected_MHz"]) for r in e)
    assert sorted(dist) == [1020, 1404, 1788, 2112, 2352, 2532, 2592]
    return dict(audit), dict(sorted(dist.items()))


def select(rows, left, right):
    # 不纳入横跨边界的采样。SMC 读数另有设备自身的延迟。
    return [r for r in rows if r["t"] <= right and r["t"] -
            max(r[k] for k in ("domainWindowS", "energyWindowS", "residencyWindowS")) >= left]


def average(rows, key, weight="domainWindowS"):
    return sum(r[key] * r[weight] for r in rows) / sum(r[weight] for r in rows)


def freq(rows, cluster):
    hist = Counter()
    for r in rows:
        hist.update(r[cluster]["ticksByMHz"])
    return sum(int(k) * n for k, n in hist.items()) / sum(hist.values())


def active_mhz(rows, table):
    hist = Counter()
    for r in rows:
        hist.update(r["gpuTicks"])
    off = hist.pop("OFF", 0)
    active = sum(hist.values())
    return (sum(table[int(k[1:])] * n for k, n in hist.items()) / active
            if active else None, active / (active + off))


def rounded(x):
    return round(x, 5) if isinstance(x, float) else x


def summarize(data, info, work):
    reports = []
    def section(name, tag, left, right, metal=True):
        rows = select(data[name], left, right)
        assert rows, tag
        m = info[name]
        state = Counter()
        for r in rows:
            state.update(r["controlTicks"])
        ghz, active = active_mhz(rows, m["table"])
        pts = [(t, c) for t, c in work[name] if left <= t <= right + 1e-7]
        speed = ((pts[-1][1] - pts[0][1]) / (pts[-1][0] - pts[0][0])
                 if metal and len(pts) >= 2 else None)
        def peak(k):
            return max((r[k] for r in rows if k in r), default=None)
        assert len({r["lowPower"] for r in rows}) == 1
        assert len({r["MaxGPUAbsolutePower"] for r in rows}) == 1
        rec = dict(run=name, section=tag, left_s=left, right_s=right, windows=len(rows),
                   lpm=rows[0]["lowPower"], target_mW=rows[0]["MaxGPUAbsolutePower"],
                   ppmMedian_mW=stats.median(r["PPMGPUPowerMax"] for r in rows),
                   gpu_W=average(rows, "gpuEnergyW"), gpuFiltered_W=average(rows, "FilteredGPUPower") / 1000,
                   gpu_MHz=ghz, gpuActive_pct=active * 100, dispatch_per_s=speed,
                   cpu_W=average(rows, "cpuW", "energyWindowS"),
                   package_W=average(rows, "packageW", "energyWindowS"),
                   system_W=average(rows, "systemW"), systemMax_W=peak("systemW"),
                   E_MHz=freq(rows, "E"), P0_MHz=freq(rows, "P0"), P1_MHz=freq(rows, "P1"),
                   leastCore_pct=min(r["leastActiveCore"] for r in rows) * 100,
                   gpuMax_C=peak("gpuPeakC"), cpuMax_C=peak("cpuPeakC"),
                   gpuTemp_n=sum("gpuPeakC" in r for r in rows), cpuTemp_n=sum("cpuPeakC" in r for r in rows),
                   fan0_RPM=average(rows, "fan0RPM"), fan1_RPM=average(rows, "fan1RPM"),
                   pwrZone_pct=state["PWR_ZONE"] * 100 / sum(state.values()),
                   ppm_pct=state["PPMTARGE"] * 100 / sum(state.values()))
        reports.append({k: rounded(v) for k, v in rec.items()})
    for n in ("cpu-high", "factory-low"):
        m = info[n]
        section(n, "cpu_low" if n == "factory-low" else "cpu_high",
                m["cpuStart"] + 1.8, m["cpuEnd"], False)
    for n, tag in [("gpu-stock", "stock"), ("gpu-20", "20W"), ("gpu-32", "32W"), ("factory-low", "low")]:
        section(n, tag, 2.5, info[n]["gpuEnd"])
    n = "crossover"
    m = info[n]
    t = m["modeTransitions"][1][0]
    section(n, "low_with_20W", 1.5, t - .30)
    section(n, "high_with_20W", t + 2.5, m["capReset"] - .01)
    section(n, "released", m["verified"] + .35, m["gpuEnd"])
    return reports


def cluster_batches(data, info):
    # 取首尾都落在负载中、且距启动至少半秒的完整主更新间隔。
    # 相邻小的补发计数也加入分子和分母。另列原始 mJ，便于调整窗口。
    output = []
    for n in ("cpu-high", "factory-low"):
        m = info[n]
        rows = data[n]
        ix = [i for i, r in enumerate(rows)
              if m["cpuStart"] + .5 < r["t"] < m["cpuEnd"] and r["cpuDeltaMJ"] >= 2000]
        assert len(ix) == 2
        a, b = ix
        span = rows[b]["t"] - rows[a]["t"]
        batch = rows[a + 1:b + 1]
        assert 1.8 < span < 2.3 and min(s["leastActiveCore"] for s in batch) > .99
        e, p0, p1, cpu = [sum(r[k] for r in batch) for k in
                          ("eDeltaMJ", "p0DeltaMJ", "p1DeltaMJ", "cpuDeltaMJ")]
        output.append(dict(run=n, begin_s=round(rows[a]["t"] - m["cpuStart"], 5),
                           end_s=round(rows[b]["t"] - m["cpuStart"], 5),
                           duration_s=round(span, 6), E_mJ=e, P0_mJ=p0, P1_mJ=p1,
                           cpu_mJ=cpu, E_W=rounded(e / span / 1000),
                           E_pct=rounded(100 * e / cpu)))
    return output


def transients(data, info):
    out = []
    for name in ("gpu-20", "gpu-32"):
        target = info[name]["capMW"]
        rows = select(data[name], 0, info[name]["gpuEnd"])
        for i in range(len(rows) - 3):
            if all(abs(s["FilteredGPUPower"] / target - 1) <= .05 for s in rows[i:i + 4]):
                break
        else:
            raise ValueError("没有连续四窗落入目标区间")
        out.append(dict(run=name, peakFiltered_W=max(s["FilteredGPUPower"] for s in rows)/1000,
                        first_of_four_s=rounded(rows[i]["t"]),
                        fourth_s=rounded(rows[i+3]["t"]), windows=len(rows),
                        in_band_after=sum(abs(s["FilteredGPUPower"]/target-1) <= .05 for s in rows[i:]),
                        after_n=len(rows)-i))
    return out


def analyze(folder):
    data, info, work = read_evidence(folder)
    audit, distribution = verify(folder, data, info, work)
    sections = summarize(data, info, work)
    batches = cluster_batches(data, info)
    steps = transients(data, info)
    by_tag = {row["section"]: row for row in sections}
    for k in ("20W", "32W"):
        assert abs(by_tag[k]["gpu_W"] / float(k[:-1]) - 1) < .05
        assert by_tag[k]["pwrZone_pct"] > 95
    for k in ("gpu_W", "gpu_MHz", "dispatch_per_s"):
        assert by_tag["20W"][k] < by_tag["32W"][k] < by_tag["stock"][k]
    for k in ("cpu_low", "low", "low_with_20W"):
        assert 17 < by_tag[k]["package_W"] < 19
    assert by_tag["low_with_20W"]["target_mW"] == by_tag["high_with_20W"]["target_mW"] == 20000
    assert by_tag["low_with_20W"]["gpu_W"] < 10
    assert by_tag["low_with_20W"]["ppm_pct"] > 40
    assert 18 < by_tag["high_with_20W"]["gpu_W"] < 22
    assert by_tag["released"]["gpu_W"] > 35
    return {"audit": audit, "e_selections": distribution, "windows": sections,
            "cluster_batches": batches, "transients": steps}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("evidence", type=Path)
    p.add_argument("--output", type=Path, help="写入一个新的目录，默认只在终端显示")
    a = p.parse_args()
    result = analyze(a.evidence)
    if a.output:
        a.output.mkdir(parents=True, exist_ok=False)
        for name in ("windows", "cluster_batches", "transients"):
            rows = result[name]
            with (a.output / (name + ".csv")).open("w", encoding="utf-8-sig", newline="") as f:
                writer = csv.DictWriter(f, fieldnames=list(rows[0]))
                writer.writeheader()
                writer.writerows(rows)
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
