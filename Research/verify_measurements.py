"""只读复算，参数为完整研究包的 evidence 目录。Python >= 3.9。"""
import argparse
import csv
import json
from pathlib import Path
import statistics


def require(ok, text):
    if not ok:
        raise ValueError(text)


def table(path):
    with path.open(encoding="utf-8-sig", newline="") as f:
        return list(csv.DictReader(f))


def verify(base):
    samples = table(base / "normal-use.csv")
    require(len(samples) == 480, "日常记录长度异常")
    t = [float(v["s"]) for v in samples]
    require(all(y > x for x, y in zip(t, t[1:])), "采集时间不递增")
    summary = {v["字段"]: v for v in table(base / "signals.csv")}
    for key, row in summary.items():
        xs = [float(r[key]) for r in samples]
        changes = [t[i] for i in range(1, len(t)) if xs[i] != xs[i-1]]
        require(len(changes) == int(row["相邻变化次数"]), key + " 变化次数异常")
        require(min(xs) - 0.000051 <= float(row["最小"]) <= min(xs) + 0.000051, key + " 最小值异常")
        require(abs(float(row["最大"]) - max(xs)) < 0.000051, key + " 最大值异常")
        if len(changes) > 1:
            spacing = [b - a for a, b in zip(changes, changes[1:])]
            require(abs(float(row["变化间隔中位数_s"]) - statistics.median(spacing)) < 0.000051,
                    key + " 变化间隔异常")
    print("热点达到 85°C 的采样", sum(float(r["peak"]) >= 85 for r in samples), "/", len(samples))
    for i in range(3):
        diffs = [abs(float(r[f"TB{i}T"]) - float(r[f"TG{i}B"])) for r in samples]
        print(f"电池 TB{i}T / TG{i}B 差异不超过 0.01°C", sum(d <= 0.01 for d in diffs))
    cases = table(base / "trace-comparison.csv")
    require(len(cases) == 12, "选档对照表缺行")
    changes = table(base / "original/dvfm-ceiling/limit-changes.csv")
    decisions = table(base / "original/dvfm-ceiling/selections.csv")
    require(len(changes) == 6, "系统限制事件不完整")
    for event in changes:
        if event["cluster"] == "E":
            require(int(event["limit_MHz"]) == 2592, "E 核上限变化")
            continue
        start = int(event["trace_ns"])
        choice = next(r for r in decisions if r["cluster"] == event["cluster"]
                      and int(r["trace_ns"]) >= start)
        delta = (int(choice["trace_ns"]) - start) / 1000
        require(choice["trace_ns"] == event["P_selection_trace_ns"] and
                choice["selected_MHz"] == event["P_selection_MHz"] and
                choice["merged_limit_MHz"] == event["limit_MHz"] and
                abs(delta - float(event["event_gap_us"])) < 0.0001, "限制和选档事件不匹配")
        print(event["cluster"], event["limit_MHz"], "MHz，对应选档事件相隔", delta, "微秒")
    for result in cases:
        source, cluster = result["原厂记录"], result["簇"]
        require(source in ("factory-frequency/baseline.csv", "factory-frequency/requests.csv",
                           "dvfm-ceiling/selections.csv"), "未知来源")
        cap = int(result["上限MHz"])
        rows = [r for r in table(base / "original" / source) if r["cluster"] == cluster]
        low = missed = 0
        for r in rows:
            chosen = int(r["selected_MHz"])
            limit = int(r.get("merged_limit_MHz", r.get("limit_MHz")))
            require(chosen == min(limit, int(r["demand_MHz"])), "原始选档不符合本轮回放假设")
            low += chosen < cap
            missed += chosen < cap <= limit
        require(len(rows) == int(result["事件数"]) and low == int(result["原厂低于自定档"])
                and missed == int(result["只看原厂上限会漏掉"]), "选档回放差异")
        print(source, cluster, cap, "原厂选低", low, "只看上限遗漏", missed)
    observations = table(base / "original/native-thermal/frequency.csv")
    sensors = table(base / "original/native-thermal/sensors.csv")
    require(len(sensors) == 333 and max(float(r["peak_C"]) for r in sensors) == 114.34,
            "满载温度对照差异")
    require(all(int(r["thermal"]) == int(r["P0_positive_ticks"]) ==
                int(r["P1_positive_ticks"]) == 0 for r in observations), "出现热状态或 CE 事件")
    windows = table(base / "windows.csv")
    require(len(observations) == 1971, "满载原始记录长度异常")
    stable = [r for r in observations if 0.3 <= float(r["s"]) < 53.255 - 0.05]
    require(len(stable) == 1576, "稳态区间变化")
    for cap in (3096, 3756):
        found = set()
        for r in stable:
            require(float(r["min_core_active"]) > 0.95, "存在不满足满载判据的窗口")
            for c in ("P0", "P1"):
                hist = {int(k.split("_")[1]): int(x) for k, x in r.items()
                        if k.startswith(c + "_") and k.endswith("_ticks") and k.split("_")[1].isdigit()}
                require(len(hist) == 20 and sum(hist.values()) > 0, "缺少驻留频点")
                mean = sum(f * count for f, count in hist.items()) / sum(hist.values())
                low = min(f for f, count in hist.items() if count)
                if low < cap:
                    found.add((float(r["s"]), c, low, int(mean < cap)))
        expected = [(float(r["窗口结束秒"]), r["簇"], int(r["最低有驻留MHz"]), int(r["均频也低于档位"]))
                    for r in windows if int(r["档位MHz"]) == cap]
        require(len(expected) == len(found) and found == set(expected), "满载窗口回放差异")
        print(cap, "有低档驻留的核簇窗口", len(found), "均频也较低", sum(r[3] for r in found))
    with (base / "interest-samples.jsonl").open() as f:
        paired = [json.loads(s)["local"] for s in f]
    require(len(paired) == 12, "一般通知的同期观测缺失")
    for result in table(base / "notification-windows.csv"):
        c = result["簇"]
        bins = [set(int(k) for k, v in r[c]["ticksByMHz"].items() if v > 0) for r in paired]
        require(len(set.union(*bins)) == int(result["出现频点数"]), "同期频点异常")
        require(sum(len(a) > 1 for a in bins) == int(result["含多个频点的窗口数"]), "同期窗口异常")
    print("已核对日常、通知对照、原厂选档和满载窗口。无系统操作。")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("evidence", type=Path)
    verify(parser.parse_args().evidence)
