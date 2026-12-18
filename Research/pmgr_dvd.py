"""Mac16,5 的 PMGR DVD 离线模型。只处理频表，不连接 IOKit 或写入硬件。"""
import argparse
import csv
import json
import sys
from bisect import bisect_left
from dataclasses import dataclass
from pathlib import Path


ONE = 1 << 16


def load_tables(path):
    """交叉核对两种编码，排除 PMGR 可能使用替代权重表的非单调情形。"""
    record = json.loads(Path(path).read_text(encoding="utf-8"))
    if (record["model"], record["build"]) != ("Mac16,5", "26A434"):
        raise ValueError("未经核对的机型或构建")
    result = {}
    for name, count in (("PCPU", 20), ("PCPU1", 20), ("ECPU", 7)):
        data = record["tables"][name]
        periods = data["periods"]
        if len(periods) != count or any(type(n) is not int or n <= 0 for n in periods):
            raise ValueError(f"{name} 周期表异常")
        table = tuple(65536000 // n for n in periods)
        if not table[0] or tuple(sorted(set(table))) != table:
            raise ValueError(f"{name} 频率没有严格递增")
        if [n * 1000 for n in table] != data["sram_khz"]:
            raise ValueError(f"{name} 两张表不一致")
        result[name] = table
    if result["PCPU"] != result["PCPU1"]:
        raise ValueError("两个 P 簇不共用同一频表")
    return result


@dataclass(frozen=True)
class Budget:
    target: int
    low: int
    high: int
    high_ticks: int
    low_ticks: int
    threshold: int

    @property
    def alternating(self):
        return min(self.high_ticks, self.low_ticks) >= self.threshold

    def limit(self, high_left):
        return self.low if high_left < self.threshold else self.high

    @property
    def states(self):
        if self.alternating:
            return (self.low, self.high)
        return (self.limit(self.high_ticks),)


def budget(table, factor, period, threshold):
    """假定 DVD 已注册。period 和 threshold 的单位均为 mach 时间刻度。"""
    if type(factor) is not int or not 0 <= factor <= ONE:
        raise ValueError("需要有效的 Q16 系数")
    if type(period) is not int or type(threshold) is not int or not 0 < threshold <= period // 4:
        raise ValueError("周期或最小时间额度不符合模型条件")
    target = table[0] + ((table[-1] - table[0]) * factor >> 16)
    i = max(1, bisect_left(table, target))
    low, high = table[i - 1], table[i]
    # 两次截断。先把高档比例截为 Q16，再换成时间刻度。
    fraction = ((target - low) << 16) // (high - low)
    ticks = (period * fraction) >> 16
    return Budget(target, low, high, ticks, period - ticks, threshold)


def exact_factor(table, mhz):
    """返回恰好命中原生档的最小系数。表外值不可当作硬件档。"""
    if mhz not in table:
        raise ValueError("需要原生频点")
    width = table[-1] - table[0]
    q = ((mhz - table[0]) * ONE + width - 1) // width
    if table[0] + (width * q >> 16) != mhz:
        raise ValueError("本档无法由一个 Q16 系数表示")
    return q


def preview(tables, period, threshold):
    p = tables["PCPU"]
    for freq in p:
        q = exact_factor(p, freq)
        for key in ("PCPU", "PCPU1"):
            if budget(tables[key], q, period, threshold).states != (freq,):
                raise ValueError("P 簇仍可能选择其他上限")
        e = budget(tables["ECPU"], q, period, threshold)
        yield freq, q, e.target, min(e.states), max(e.states), int(e.alternating)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tables", type=Path, help="已捕获的 PMGR 频表 JSON")
    parser.add_argument("--period-us", type=int, default=8000, help="对照设备树的周期，微秒")
    parser.add_argument("--threshold-us", type=int, default=1000, help="对照设备树的阈值，微秒")
    args = parser.parse_args()
    # 本机 mach_timebase_info 为 125/3 ns，即每微秒 24 tick。
    rows = list(preview(load_tables(args.tables), args.period_us * 24, args.threshold_us * 24))
    writer = csv.writer(sys.stdout)
    writer.writerow(["P0及P1上限MHz", "最小精确系数Q16", "E插值MHz",
                     "E最低候选上限MHz", "E最高候选上限MHz", "E交替候选"])
    writer.writerows(rows)
