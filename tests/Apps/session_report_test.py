"""Unit tests for the Session report's collector (scripts/session-report/report.py)."""
import importlib.util
import json
from pathlib import Path
import unittest
from unittest.mock import patch, Mock

spec = importlib.util.spec_from_file_location("report", Path(__file__).resolve().parents[2] / "scripts/session-report/report.py")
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

    def test_live_sample_takes_newest_page_without_backfill(self):
        d = self.device
        for end in (2_000_000, 2_100_000):
            d.next_read.clear()
            replies = [streams((10, end-200, end), more=True), levels(end-100)]
            with patch.object(report, "cli", side_effect=[(json.dumps(p[0][0]), None) for p in replies]) as cli:
                d.add(d.read("Inspector", end, live=True))
            calls = [c.args for c in cli.call_args_list]
            self.assertEqual([a[1] for a in calls], ["streams", "levels"])
            for args in calls:
                self.assertIn(end-60000, args)
                self.assertEqual(args[-2:], ("--max-pages", 1))
            self.assertFalse(d.errors)
            self.assertFalse(d.reads["streams"]["collection"]["backfill_pending"])
            self.assertIsNone(d.stream_batch)
            self.assertGreater(d.retry_at, 0)

    def test_empty_history_slice_advances_past_the_requested_range(self):
        d = self.device
        d.reads = {"levels": {"collection": {"preview": True}}}
        d.next_read = {"streams": float("inf"), "joins": float("inf")}
        page = levels(to_ms=d.start + 180000)[0][0]
        with patch.object(report, "cli", return_value=(json.dumps(page), None)) as cli:
            d.add(d.read("Inspector", 2_000_000, live=True, history=True))
        self.assertIn(d.start + 180000, cli.call_args.args)
        self.assertEqual(d.level_from, d.start + 180001)
        self.assertTrue(d.reads["levels"]["collection"]["backfill_pending"])

    def test_live_preview_then_bounded_resume(self):
        d = self.device
        d.reads = {"joins": {}}  # visited before, so every due history is read
        def visit(level_page, stream_page):
            d.next_read = {"joins": float("inf")}
            replies = [(json.dumps(page[0][0]), None) for page in (level_page, stream_page)]
            with patch.object(report, "cli", side_effect=replies) as cli:
                d.add(d.read("Inspector", 2_000_000, live=True, history=True))
            return [call.args for call in cli.call_args_list]

        level_args, stream_args = visit(levels(1_999_900), streams((3, 1_999_900, 2_000_000), more=True))
        self.assertIn(1_992_000, level_args)
        self.assertEqual(stream_args[-2:], ("--max-pages", 1))
        self.assertEqual(d.level_from, d.start)
        self.assertEqual(d.failures["streams"], 0)
        level_args, stream_args = visit(levels(d.start, more=True), streams((2, 1_600_000, 1_600_001), more=True))
        self.assertEqual(stream_args[-4:], ("--before-seq", 3, "--max-pages", 4))
        self.assertEqual(d.level_from, d.start + 1)
        visit(levels(2_000_000), streams((4, 2_000_000, 2_000_000), more=True))
        _, args = visit(levels(1_999_900, 2_000_000), streams((1, d.start, d.start)))
        self.assertEqual(args[-4:], ("--before-seq", 2, "--max-pages", 4))
        self.assertEqual(d.since["streams"], 1_999_900 - report.OVERLAP_MS)
        self.assertIsNone(d.stream_batch)
        self.assertEqual(len(d.levels), 3)
        self.assertFalse(d.continuity["streams"]["issues"])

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
        self.assertGreater(d.retry_at, 0)
        self.assertEqual(d.retry_at, min(d.next_read.values()))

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

    def test_scheduling_counters_survive_report_export(self):
        c = report.Collection("Inspector", 1_000_000)
        stats = {"report_waiting": 7, "dropped": 3}
        sync = {"peers": [{"peer": "B", "status": "repairing", "next_retry_ms": 1234}], "omitted": 0}
        c.graph = {"devices": {"A": {"gossip_scheduling": stats, "gossip_synchronization": sync}}}
        c.devices, c.names = {"A": self.device}, {"A": "Kitchen"}
        self.assertEqual(c.data()["devices"][0]["gossip_scheduling"], stats)
        self.assertEqual(c.data()["devices"][0]["gossip_synchronization"], sync)
        c.graph = {"devices": {}}
        self.assertIsNone(c.data()["devices"][0]["gossip_scheduling"])

    def test_links_parts_and_devices_that_stopped_answering(self):
        c = report.Collection("Inspector", 1_000_000)
        def look(devices):
            graph = {"session": "S", "devices": devices, "names": {}, "coverage": {"missing": []},
                     "stats": {"gossip_kinds": {"relay": {"copies": [2, 500]}}}}
            with patch.object(report, "cli", return_value=(json.dumps(graph), None)):
                self.assertIsNone(c.look())
            return c.data()
        first = look({"A": {"neighbours": ["B"]}, "B": {"neighbours": ["A"]}, "C": {"neighbours": ["D"]}, "D": {"neighbours": []}})
        self.assertEqual(sorted(first["coverage"]["groups"]), [["A", "B"], ["C", "D"]])
        self.assertEqual(first["coverage"]["gone"], {})
        self.assertEqual(first["devices"][0]["now"]["links"], ["B"])
        self.assertEqual(first["gossip_kinds"]["relay"]["copies"], [2, 500])
        later = look({"A": {"neighbours": ["B"]}, "B": {"neighbours": ["A"]}})
        self.assertEqual(set(later["coverage"]["gone"]), {"C", "D"})
        self.assertEqual(later["coverage"]["groups"], [["A", "B"]])

    def test_another_session_is_left_out(self):
        got, _ = levels(1_000_000)
        self.device.add({"levels": ([{**got[0], "session": "other"}], None)})
        self.assertEqual(self.device.levels, [])


class JoinCursorTest(unittest.TestCase):
    def setUp(self):
        self.d = report.Device("A", "S", 1_000_000)

    def joins(self, *seqs, history="J", after=0, **extra):
        return [{"history_id": history, "after_seq": after, "more": False,
                 "join_graph": {"observations": [{"seq": n, "at_ms": 1_000_000 + n,
                                                   "session": "S"} for n in seqs]}, **extra}], None

    def test_completed_download_enables_delta_and_empty_delta_keeps_cursor(self):
        self.d.add({"joins": self.joins(3, 2, 1)})
        self.assertEqual(self.d.join_cursor, {"history_id": "J", "after_seq": 3})
        self.d.add({"joins": self.joins(after=3, rolled=True)})
        self.assertEqual(self.d.join_cursor["after_seq"], 3)
        self.assertNotIn("joins", self.d.rolled)
        self.assertEqual(self.d.continuity["joins"]["issues"], [])

    def test_request_uses_cursor_and_retains_new_neighbour_events(self):
        self.d.add({"joins": self.joins(3, 2, 1)})
        self.d.next_read = {"levels": float("inf"), "streams": float("inf")}
        self.d.next_read["joins"] = 0
        got, _ = self.joins(4, after=3)
        with patch.object(report, "cli", return_value=(report.json.dumps(got[0]), None)) as cli:
            found = self.d.read("Inspector", 2_000_000)
        args = cli.call_args.args
        self.assertIn("--after-seq", args)
        self.assertIn("--history-id", args)
        self.assertNotIn("--since-ms", args)
        self.d.add(found)
        self.assertEqual(self.d.join_cursor["after_seq"], 4)
        self.assertEqual(len(self.d.events["joins"]), 4)

    def test_partial_download_never_advances_cursor(self):
        self.d.add({"joins": self.joins(3, 2, 1)})
        got, _ = self.joins(7, 6, after=3, more=True)
        self.d.add({"joins": (got, "timed out")})
        self.assertEqual(self.d.join_cursor["after_seq"], 3)
        self.d.add({"joins": self.joins(7, 6, 5, 4, after=3)})
        self.assertEqual(self.d.join_cursor["after_seq"], 7)
        self.assertEqual(len(self.d.events["joins"]), 7)

    def test_restart_discards_old_cursor_and_rereads_full_history(self):
        self.d.add({"joins": self.joins(3, 2, 1)})
        self.d.add({"joins": self.joins(1, history="NEW")})
        self.assertIsNone(self.d.join_cursor)
        self.d.add({"joins": self.joins(1, history="NEW")})
        self.assertEqual(self.d.join_cursor, {"history_id": "NEW", "after_seq": 1})
        self.assertEqual(len(self.d.events["joins"]), 4)

    def test_retention_boundary_is_preserved(self):
        self.d.add({"joins": self.joins(3, 2, 1)})
        self.d.add({"joins": self.joins(100, after=3, rolled=True, retention_boundary=True)})
        self.assertIn("joins", self.d.rolled)
        self.assertEqual(self.d.continuity["joins"]["issues"][0]["reason"], "retention_boundary")

    def test_older_export_does_not_enable_unsupported_cursor(self):
        got, _ = self.joins(3, 2, 1)
        del got[0]["after_seq"]
        self.d.add({"joins": (got, None)})
        self.assertIsNone(self.d.join_cursor)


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
        for options, reason in [({"end": 20000}, "stale_level_data"),
                                ({"errors": {"streams": "timed out"}}, "latest_read_failed")]:
            result = self.evidence(**options)
            self.assertEqual(result["at_range_end"]["state"], "unknown")
            self.assertEqual(result["at_range_end"]["reason"], reason)
            self.assertEqual(result["sample_counts"], {"silence_measured": 1})

    def test_an_answering_device_with_no_levels_is_ok(self):
        state = lambda *a, **k: report.playback_evidence(*a, **k)["at_range_end"]["state"]
        self.assertEqual(state([], [], 1000, {}, True), "ok")
        self.assertEqual(state([], [], 1000, {"levels": "timed out"}, True), "unknown")
        fault = [{"action": "playback", "playback": {"from_ms": 900, "to_ms": 990, "status": "missing_frames"}}]
        self.assertEqual(state([], fault, 1000, {}, True), "unknown")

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


class CollectionSchedulingTest(unittest.TestCase):
    def tearDown(self):
        report.STOP.clear()

    def test_executor_has_no_backlog_and_busy_devices_are_not_repeated(self):
        devices = [report.Device(str(i), "S", 0) for i in range(100)]
        pool, read = Mock(), Mock()
        for _ in range(10):
            report.start_read(pool, read, devices, "Inspector", 100)
        self.assertEqual(pool.submit.call_count, report.MAX_DEVICE_READS)
        self.assertEqual(sum(d.busy for d in devices), report.MAX_DEVICE_READS)
        devices[0].busy, devices[0].retry_at = False, 200
        report.start_read(pool, read, devices, "Inspector", 100)
        self.assertEqual(pool.submit.call_count, report.MAX_DEVICE_READS + 1)
        self.assertTrue(devices[3].busy)

    def test_every_device_is_read_once_before_any_is_read_again(self):
        d = report.Device("A", "S", 0)
        asked = []

        def cli(*args, **_):
            asked.append(args)
            return json.dumps(levels(1000)[0][0]), None
        with patch.object(report, "cli", cli):
            d.add(d.read("Inspector", 100_000, live=True, history=True))
        self.assertEqual([a[1] for a in asked], ["levels"])
        self.assertIn(92_000, asked[0])
        self.assertEqual((d.level_from, d.retry_at), (0, 0))
        other = report.Device("B", "S", 0)
        pool = Mock()
        report.start_read(pool, Mock(), [d, other], "Inspector", 100)
        self.assertTrue(other.busy)
        self.assertFalse(d.busy)

    def test_retry_backoff_is_per_history_and_capped(self):
        d = report.Device("A", "S", 0)
        with patch.object(report.random, "uniform", return_value=1), patch.object(report.time, "monotonic", return_value=100):
            d.add({"levels": ([], "timeout")})
            self.assertEqual(d.next_read["levels"], 115)
            d.add({"levels": ([], "timeout")})
            self.assertEqual(d.next_read["levels"], 130)
            d.add({"streams": streams()})
            self.assertEqual(d.failures["levels"], 2)
            self.assertEqual(d.failures["streams"], 0)
            for _ in range(10):
                d.add({"levels": ([], "timeout")})
            self.assertEqual(d.next_read["levels"], 220)
            d.add({"levels": levels(1000)})
            self.assertEqual(d.failures["levels"], 0)
            self.assertEqual(d.next_read["levels"], 110)

    def test_due_histories_only_and_metrics_are_retained(self):
        d = report.Device("A", "S", 0)
        d.next_read = {"joins": float("inf"), "streams": float("inf")}
        with patch.object(report, "cli", return_value=('{"session":"S","samples":[],"more":false}\n', None)) as cli:
            got = d.read("Inspector", 1000)
        self.assertEqual(list(got), ["levels"])
        cli.assert_called_once()
        d.add(got)
        self.assertGreater(d.reads["levels"]["collection"]["bytes"], 0)
        self.assertIn("duration_ms", d.reads["levels"]["collection"])

    def test_successful_join_reads_are_less_frequent_and_slow_reads_are_paced(self):
        d = report.Device("A", "S", 0)
        with patch.object(report.random, "uniform", return_value=1), patch.object(report.time, "monotonic", return_value=100):
            d.read_metrics["levels"] = {"duration_ms": 30000}
            d.add({"levels": levels(1000), "joins": ([{"history_id":"J", "join_graph":{"observations":[]}}], None)})
            self.assertEqual(d.next_read["levels"], 160)
            self.assertEqual(d.next_read["joins"], 160)

    def test_cancellation_prevents_launching_cli(self):
        report.STOP.set()
        with patch.object(report.subprocess, "Popen") as launch:
            self.assertEqual(report.cli("graph"), ("", "cancelled"))
            launch.assert_not_called()

    def test_completed_cli_preserves_output_and_exit_error(self):
        process = Mock(returncode=0)
        process.poll.return_value = 0
        process.communicate.return_value = ('{"ok":true}\n', '')
        with patch.object(report.subprocess, "Popen", return_value=process):
            self.assertEqual(report.cli("graph"), ('{"ok":true}\n', None))
            process.returncode = 1
            process.communicate.return_value = ('', 'unavailable')
            self.assertEqual(report.cli("graph"), ('', 'unavailable'))

    @unittest.skipIf(report.os.name == "nt", "POSIX process group cancellation")
    def test_cancellation_kills_cli_group_and_retains_complete_lines(self):
        process = Mock(pid=12345)
        process.poll.return_value = None
        def interrupted(**kwargs):
            if kwargs:
                report.STOP.set()
                raise report.subprocess.TimeoutExpired("cli", 0.2)
            return '{"more":true}\npartial', ''
        process.communicate.side_effect = interrupted
        with patch.object(report.subprocess, "Popen", return_value=process), patch.object(report.os, "killpg") as kill:
            self.assertEqual(report.cli("inspect", "levels"), ('{"more":true}', "cancelled"))
        kill.assert_called_once_with(12345, report.signal.SIGKILL)


if __name__ == "__main__":
    unittest.main()
