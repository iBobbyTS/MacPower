"""只解析已取得的 26A434 CPMS 客户端快照。无 IOKit、权限申请或硬件操作。"""
import argparse
import json
from pathlib import Path
import struct

SNAPSHOT_BYTES = 0x640
PACKAGE_ID = 2
RECORDS = {"thermal_input": (0x138, 0x1B8), "thermal_resolved": (0x1C0, 0x240)}
ENTRY = struct.Struct("<B3xIQ")


def parse(blob):
    """按两组各自的计数读取。不以另一组中的条目填补缺失或猜测瓦数。"""
    if len(blob) != SNAPSHOT_BYTES:
        raise ValueError("长度与研究采用的 1600 字节快照不匹配")
    result = {}
    for name, (start, count_offset) in RECORDS.items():
        count, = struct.unpack_from("<I", blob, count_offset)
        if count > (count_offset - start) // ENTRY.size:
            raise ValueError(f"{name} 的记录数越界")
        values = []
        details_seen = set()
        for index in range(count):
            client, raw, details = ENTRY.unpack_from(blob, start + index * ENTRY.size)
            if client != PACKAGE_ID:
                raise ValueError(f"{name} 记录的客户端与本机 package 编号不符")
            if details in details_seen:
                raise ValueError(f"{name} 含有重复的明细标识")
            details_seen.add(details)
            values.append({"details": f"0x{details:016x}", "budget_raw": raw})
        default = next((r["budget_raw"] for r in values if int(r["details"], 16) == 0), None)
        result[name] = {"count": count, "entries": values, "default_raw": default}
    return result


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("snapshot", type=Path, help="本机 26A434 的 package 客户端原始状态文件")
    args = p.parse_args()
    try:
        with args.snapshot.open("rb") as f:
            data = f.read(SNAPSHOT_BYTES + 1)
        result = parse(data)
    except (ValueError, OSError) as ex:
        p.error(str(ex))
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
