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

    def test_stream_reset_keeps_old_rows_and_rewinds_request(self):
        d = self.device
        d.add({"streams": streams((50, 2_000_000, 2_001_000))})
        d.add({"streams": streams((1, 1_100_000, 1_101_000), history_id="NEW")})
        self.assertEqual(len(d.events["streams"]), 2)
        self.assertEqual(d.since["streams"], d.start - report.OVERLAP_MS)
        self.assertEqual(d.continuity["streams"]["issues"][0]["reason"], "history_reset")
        d.add({"streams": streams((2, 1_110_000, 1_111_000), history_id="NEW")})
        self.assertEqual(len(d.continuity["streams"]["issues"]), 1)

    def test_reset_on_empty_page_is_detected(self):
        d = self.device
        d.add({"streams": streams((50, 2_000_000, 2_001_000))})
        d.add({"streams": streams(history_id="NEW")})
        self.assertEqual(d.continuity["streams"]["issues"][0]["reason"], "history_reset")
        self.assertEqual(d.since["streams"], d.start - report.OVERLAP_MS)

    def test_sequence_gap_survives_later_success(self):
        d = self.device
        d.add({"streams": streams((10, 1_000_000, 1_001_000))})
        d.add({"streams": streams((14, 1_040_000, 1_041_000), (13, 1_030_000, 1_031_000))})
        gap = d.continuity["streams"]["issues"][0]
        self.assertEqual((gap["reason"], gap["first_seq"], gap["last_seq"]), ("sequence_gap", 11, 12))
        d.add({"streams": streams((15, 1_050_000, 1_051_000), (14, 1_040_000, 1_041_000))})
        self.assertEqual(len(d.continuity["streams"]["issues"]), 1)
        self.assertEqual(d.errors.get("streams"), None)

    def test_partial_download_can_fill_sequence_gap(self):
        d = self.device
        d.add({"streams": streams((10, 1_000_000, 1_001_000))})
        got, _ = streams((11, 1_010_000, 1_011_000))
        d.add({"streams": (got, "timed out")})
        d.add({"streams": streams((12, 1_020_000, 1_021_000))})
        self.assertEqual(d.continuity["streams"]["issues"], [])

    def test_join_sequences_are_not_assumed_consecutive(self):
        def joins(seq):
            return [{"history_id": "J", "more": False, "join_graph": {"observations": [
                {"seq": seq, "at_ms": 1_000_000 + seq, "session": "S"}]}}], None
        self.device.add({"joins": joins(10)})
        self.device.add({"joins": joins(20)})
        self.assertEqual(self.device.continuity["joins"]["issues"], [])

    def test_level_reset_rewinds_without_old_generation_advancing_cursor(self):
        d = self.device
        d.add({"levels": levels(2_000_000, history_id="OLD")})
        d.add({"levels": levels(1_100_000, history_id="NEW")})
        self.assertEqual(d.level_from, d.start)
        d.add({"levels": levels(1_100_000, 1_101_000, history_id="NEW")})
        self.assertEqual(d.level_from, 1_101_001)
        self.assertEqual(len(d.levels), 3)
        self.assertEqual(d.continuity["levels"]["issues"][0]["reason"], "history_reset")

    def test_level_retention_gap_is_preserved_without_assuming_sampling_rate(self):
        d = self.device
        d.add({"levels": levels(1_000_000, history_id="H")})
        d.add({"levels": levels(1_100_000, history_id="H")})
        self.assertEqual(d.continuity["levels"]["issues"], [])
        d.add({"levels": levels(1_200_000, history_id="H", truncated=True,
                                from_ms=1_100_001, oldest_ms=1_200_000, dropped=12)})
        d.add({"levels": levels(1_201_000, history_id="H")})
        gap = d.continuity["levels"]["issues"][0]
        self.assertEqual((gap["reason"], gap["from_ms"], gap["oldest_ms"]),
                         ("retention_gap", 1_100_001, 1_200_000))

    def test_level_replay_deduplicates_within_each_generation(self):
        d = self.device
        d.add({"levels": levels(1_000_000, history_id="OLD")})
        d.add({"levels": levels(1_000_000, history_id="NEW")})
        d.add({"levels": levels(1_000_000, history_id="NEW")})
        self.assertEqual(len(d.levels), 2)

    def test_mixed_generations_do_not_claim_success(self):
        d = self.device
        old, _ = streams((10, 1_000_000, 1_001_000))
        new, _ = streams((1, 1_020_000, 1_021_000), history_id="NEW")
        d.add({"streams": (old + new, None)})
        self.assertEqual(d.errors["streams"], "history changed during export")
        self.assertIsNone(d.reads["streams"]["succeeded_at_ms"])
        self.assertEqual(d.continuity["streams"]["issues"][0]["reason"], "mixed_history_ids")

    def test_another_session_is_left_out(self):
        got, _ = levels(1_000_000)
        self.device.add({"levels": ([{**got[0], "session": "other"}], None)})
        self.assertEqual(self.device.levels, [])


class PlaybackEvidenceTest(unittest.TestCase):
    def evidence(self, peak=-96, status="continuous", packets=20, at=1000, end=1100,
                 volume=50, errors=None, with_window=True):
        sample = level(at)
        sample["levels"]["speaker"].update(peak_db=peak, volume_pct=volume)
        rows = [report.level_row(sample)]
        decisions = [{"action": "playback", "playback": {
            "from_ms": 900, "to_ms": 1200, "status": status, "packets": packets}}] if with_window else []
        return report.playback_evidence(rows, decisions, end, errors or {})

    def test_silence_requires_matching_received_playback(self):
        self.assertEqual(self.evidence()["at_range_end"]["state"], "silence_measured")
        self.assertEqual(self.evidence(with_window=False)["at_range_end"]["state"], "unknown")
        self.assertEqual(self.evidence(status="unknown")["at_range_end"]["state"], "unknown")
        self.assertEqual(self.evidence(packets=0)["at_range_end"]["state"], "unknown")

    def test_quiet_signal_is_not_silence(self):
        self.assertEqual(self.evidence(peak=-80)["at_range_end"]["state"], "signal_measured")

    def test_muted_output_is_separate_from_silent_signal(self):
        for peak in (-96, -20):
            self.assertEqual(self.evidence(peak=peak, volume=0)["at_range_end"]["state"], "muted")

    def test_missing_level_is_unknown_and_native_fault_is_explicit(self):
        self.assertEqual(self.evidence(peak=None)["at_range_end"]["state"], "unknown")
        self.assertEqual(self.evidence(status="callbacks_stalled")["at_range_end"]["state"], "playback_fault")
        self.assertEqual(self.evidence(status="missing_frames")["at_range_end"]["state"], "playback_fault")

    def test_stale_or_failed_refresh_retains_historical_measurements(self):
        for options, reason in [({"end": 5000}, "stale_level_data"),
                                ({"errors": {"streams": "timed out"}}, "latest_read_failed")]:
            result = self.evidence(**options)
            self.assertEqual(result["at_range_end"]["state"], "unknown")
            self.assertEqual(result["at_range_end"]["reason"], reason)
            self.assertEqual(result["sample_counts"], {"silence_measured": 1})

    def test_empty_data_is_unknown(self):
        self.assertEqual(report.playback_evidence([], [], 1000, {})["at_range_end"]["reason"], "no_level_data")

    def test_windows_expire_and_overlapping_fault_is_not_hidden(self):
        samples = [report.level_row(level(t)) for t in (1000, 1300, 2000)]
        decisions = [{"action": "playback", "playback": p} for p in [
            {"from_ms": 900, "to_ms": 1500, "status": "continuous", "packets": 10},
            {"from_ms": 1200, "to_ms": 1400, "status": "missing_frames", "packets": 1}]]
        result = report.playback_evidence(samples, decisions, 2000, {})
        self.assertEqual(result["sample_counts"], {"signal_measured": 1, "playback_fault": 1, "unknown": 1})
        self.assertEqual(result["at_range_end"]["reason"], "no_matching_playback_data")


if __name__ == "__main__":
    unittest.main()
