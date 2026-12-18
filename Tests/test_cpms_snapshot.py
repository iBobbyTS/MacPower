"""按本机 26A434 静态布局构造互不相同的输入与已分配记录。"""
import struct
import unittest

from Research.cpms_snapshot import parse


class SnapshotTests(unittest.TestCase):
    def test_separate_groups(self):
        data = bytearray(1600)
        struct.pack_into("<B3xIQ", data, 312, 2, 41001, 0)
        struct.pack_into("<B3xIQ", data, 328, 2, 123, 7)
        struct.pack_into("<I", data, 440, 2)
        struct.pack_into("<B3xIQ", data, 448, 2, 31002, 0)
        struct.pack_into("<I", data, 576, 1)
        # 已分配数组中超出自身 count 的旧数据不得混入。
        struct.pack_into("<B3xIQ", data, 464, 2, 999, 0)
        actual = parse(data)
        self.assertEqual(actual["thermal_input"]["count"], 2)
        self.assertEqual(actual["thermal_resolved"]["count"], 1)
        self.assertEqual(actual["thermal_input"]["default_raw"], 41001)
        self.assertEqual(actual["thermal_resolved"]["default_raw"], 31002)

    def test_only_resolved(self):
        data = bytearray(1600)
        struct.pack_into("<I", data, 576, 1)
        struct.pack_into("<B3xIQ", data, 448, 2, 0, 0)
        self.assertEqual(parse(data)["thermal_resolved"]["default_raw"], 0)
        self.assertIsNone(parse(data)["thermal_input"]["default_raw"])

    def test_only_input(self):
        data = bytearray(1600)
        struct.pack_into("<I", data, 440, 1)
        struct.pack_into("<B3xIQ", data, 312, 2, 0xFFFFFFFF, 1)
        actual = parse(data)
        self.assertIsNone(actual["thermal_input"]["default_raw"])
        self.assertEqual(actual["thermal_input"]["entries"][0]["budget_raw"], 0xFFFFFFFF)
        self.assertEqual(actual["thermal_resolved"]["entries"], [])

    def test_limits(self):
        for length in (0, 448, 1599, 1601):
            with self.subTest(length=length), self.assertRaises(ValueError):
                parse(bytearray(length))
        for pos in (440, 576):
            for n in (9, 65535, 0xFFFFFFFF):
                data = bytearray(1600)
                struct.pack_into("<I", data, pos, n)
                with self.subTest(pos=pos, n=n), self.assertRaises(ValueError):
                    parse(data)

    def test_full(self):
        for count, base in ((440, 312), (576, 448)):
            data = bytearray(1600)
            struct.pack_into("<I", data, count, 8)
            for i in range(8):
                struct.pack_into("<B3xIQ", data, base + 16*i, 2, 19+i, i)
            self.assertEqual(sum(g["count"] for g in parse(data).values()), 8)

    def test_other_client_or_duplicate(self):
        for count, base in ((440, 312), (576, 448)):
            data = bytearray(1600)
            struct.pack_into("<I", data, count, 2)
            for client in (1, 2):
                struct.pack_into("<B3xIQ", data, base, 2, 100, 0)
                struct.pack_into("<B3xIQ", data, base + 16, client, 200, 0)
                with self.subTest(client=client), self.assertRaises(ValueError):
                    parse(data)


if __name__ == "__main__":
    unittest.main()
