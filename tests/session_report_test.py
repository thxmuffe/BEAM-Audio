"""Unit tests for the Session report's collector (scripts/session-report/report.py)."""
import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location("report", Path(__file__).resolve().parents[1] / "scripts/session-report/report.py")
report = importlib.util.module_from_spec(spec)
spec.loader.exec_module(report)


def level(at):
    return {"at_ms": at, "levels": {"speaker": {"peak_db": -20}}}


def levels(*at, **more):
    return [{"session": "S", "samples": [level(t) for t in at], "more": False, **more}], None


def streams(*rows, **more):
    return [{"history_id": "H", "more": False, "decision_graph": {"observations": [
        {"seq": seq, "at_ms": at, "session": "S", "playback": {"to_ms": to}} for seq, at, to in rows]}, **more}], None


class DeviceTest(unittest.TestCase):
    def setUp(self):
        self.device = report.Device("A", "S", 1_000_000)

    def test_reads_add_up_and_a_grown_row_replaces_itself(self):
        d = self.device
        d.add({"levels": levels(1_000_000, 1_000_250), "streams": streams((1, 1_000_000, 1_010_000))})
        self.assertEqual(d.level_from, 1_000_251)
        d.add({"levels": levels(1_000_500), "streams": streams((1, 1_000_000, 1_050_000), (2, 1_050_000, 1_051_000))})
        view = d.view(1_000_000, 1_060_000)
        self.assertEqual([r[0] for r in view["levels"]], [1_000_000, 1_000_250, 1_000_500])
        self.assertEqual([o["playback"]["to_ms"] for o in view["decisions"]], [1_050_000, 1_051_000])
        # The newest rows are read again: they may still grow.
        self.assertEqual(d.since["streams"], 1_050_000 - report.OVERLAP_MS)
        self.assertEqual([r[0] for r in d.view(1_000_300, 1_060_000)["levels"]], [1_000_500])

    def test_a_failed_read_keeps_what_came_before(self):
        d = self.device
        d.add({"levels": levels(1_000_000), "streams": streams((1, 1_000_000, 1_000_000)), "joins": ([], "x")})
        since = dict(d.since)
        d.add({k: ([], "timed out") for k in ("levels", "streams", "joins")})
        self.assertEqual((len(d.levels), len(d.events["streams"]), d.since), (1, 1, since))
        self.assertGreater(d.retry_at, 0)
        d.add({"levels": levels(1_000_250)})
        self.assertNotIn("levels", d.errors)
        self.assertEqual(d.retry_at, 0)

    def test_discarded_history_is_a_loss_only_when_not_read_before(self):
        d = self.device
        d.add({"streams": streams((9, 1_500_000, 1_500_000)), "levels": levels(1_000_000)})
        self.assertEqual(d.rolled, set())
        # The Device dropped old rows, but this read reaches back to what is already here.
        d.add({"streams": streams((12, 1_600_000, 1_600_000), (8, 1_300_000, 1_300_000), dropped=5),
               "levels": levels(1_000_250, dropped=5, truncated=False)})
        self.assertEqual(d.rolled, set())
        d.add({"streams": streams((99, 9_000_000, 9_000_000), dropped=90), "levels": levels(9_000_000, dropped=9, truncated=True)})
        self.assertEqual(d.rolled, {"streams", "levels"})

    def test_failed_refresh_preserves_success_time_and_history_boundaries(self):
        d = self.device
        d.add({"streams": streams((1, 1_000_000, 1_001_000), dropped=3, next_seq=2)})
        first = d.view(0, 2_000_000)["reads"]["streams"]
        d.add({"streams": ([], "timed out")})
        read = d.view(0, 2_000_000)["reads"]["streams"]
        self.assertEqual(read["succeeded_at_ms"], first["succeeded_at_ms"])
        self.assertEqual(read["error"], "timed out")
        self.assertEqual(read["last_success_pages"][0]["history_id"], "H")
        self.assertEqual(read["last_success_pages"][0]["dropped"], 3)
        self.assertEqual(read["last_success_pages"][0]["next_seq"], 2)
        self.assertNotIn("decision_graph", read["last_success_pages"][0])

    def test_discovery_does_not_claim_a_session_total(self):
        c = report.Collection("Inspector", 1_000_000)
        c.graph = {"devices": {}}
        c.devices = {"A": self.device}
        c.names = {"A": "Kitchen"}
        c.trouble = "timed out"
        data = c.data()
        self.assertIsNone(data["coverage"]["expected_devices"])
        self.assertEqual(data["coverage"]["discovered_devices"], 1)
        self.assertEqual(data["coverage"]["graph_error"], "timed out")
        self.assertIsNone(data["devices"][0]["now"])

    def test_another_session_is_left_out(self):
        got, _ = levels(1_000_000)
        self.device.add({"levels": ([{**got[0], "session": "other"}], None)})
        self.assertEqual(self.device.levels, [])


if __name__ == "__main__":
    unittest.main()
