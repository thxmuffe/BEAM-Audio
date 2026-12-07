"""Optional traffic assertions, without starting Devices or using the network."""
import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location("session_load", Path(__file__).with_name("session-load.py"))
load = importlib.util.module_from_spec(spec)
spec.loader.exec_module(load)


class GossipLimitsTest(unittest.TestCase):
    def test_explicit_caps_pass_at_limit_and_fail_above_it(self):
        graph = {"stats": {"gossip_reporting_devices": 3, "gossip_sent": 10, "gossip_received": 12}}
        self.assertTrue(all(c["passed"] for c in load.gossip_checks(graph, 3, 10, 12)))
        self.assertFalse(any(c["passed"] for c in load.gossip_checks(graph, 3, 9, 11)))

    def test_missing_counter_reports_never_pass_a_cap(self):
        self.assertFalse(load.gossip_checks({}, 3, 100)[0]["passed"])
        graph = {"stats": {"gossip_reporting_devices": 2, "gossip_sent": 0}}
        self.assertFalse(load.gossip_checks(graph, 3, 100)[0]["passed"])

    def test_no_implicit_cap(self):
        self.assertEqual(load.gossip_checks({}, 3), [])


if __name__ == "__main__":
    unittest.main()
