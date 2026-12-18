import unittest
from Research.cluster_transitions import replay, shadow, state


class ClusterSafety(unittest.TestCase):
    def setUp(self):
        self.active = dict(downTicks=0, idleTicks=1, ticksByMHz={"4512": 30})
        self.sample = dict(ok=True, start=1, end=1.05, validSensors=112,
                           P0=self.active.copy(), P1=self.active.copy())
        self.choices = [(1.01, 1260), (1.02, 4512)]

    def test_cluster_power_change(self):
        self.assertEqual(shadow(self.sample, self.choices, 1.06), (1260, 3096))
        for k in ("P0","P1"):
            for value in (None, {}, dict(self.active, downTicks=1),
                          dict(self.active, ticksByMHz={}), dict(self.active,idleTicks=-1)):
                self.assertIsNone(shadow(dict(self.sample, **{k:value}), self.choices, 1.06))
        self.assertEqual(state(dict(self.active,ticksByMHz={})), "idle")
        self.assertEqual(state(dict(self.active,downTicks=1)), "down")

    def test_no_historical_fallback(self):
        for t in (1.0, 1.21):
            self.assertIsNone(shadow(self.sample, self.choices, t))
        for changes in (dict(validSensors=106), dict(ok=False)):
            self.assertIsNone(shadow(dict(self.sample,**changes),self.choices,1.06))
        for choices in ([], [None,None], [(0.1,4512), (1.01,1260)]):
            self.assertIsNone(shadow(self.sample,choices,1.06))

    def test_trace_delivery_and_offline(self):
        sleep=dict(self.sample,end=1.10,P1=dict(self.active,downTicks=5))
        data=[self.sample,sleep,dict(self.sample,end=1.16)]
        events=[(1.01,1.02,0,4512),(1.02,1.03,1,4512),(1.04,1.07,1,1260),
                (1.03,1.08,1,3756)]
        rows=list(replay(data,events))
        self.assertEqual(rows[6][4:],(3096,3096))
        self.assertEqual(rows[9][4:],(3096,1260))
        self.assertEqual(rows[11][4:],(None,None))
