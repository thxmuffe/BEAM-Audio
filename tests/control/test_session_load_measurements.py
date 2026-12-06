import sys
import unittest
import tempfile
from types import SimpleNamespace
from unittest.mock import patch

from session_load_audio import check_session_graph, check_stream_teardown, collect_graphs, monitor_progress, graph_audio, speaker_startup, frame_progress
from pathlib import Path

MACHINE = "Mac" if sys.platform == "darwin" else "machine"


class MonitorProgressTests(unittest.TestCase):
    def test_missing_and_duplicate_blocks(self):
        request = {"event": "gossip_sent", "topic": "collect_request:ID", "value": {"kind": "monitor_graph"}}
        first = {"event": "gossip_sent", "topic": "collect_answer:ID:0", "author": "B"}
        second = {**first, "topic": "collect_answer:ID:1"}
        received = {**first, "event": "gossip_received"}
        progress, failures = monitor_progress([("A", request), ("B", first), ("B", second),
                                               ("A", received), ("A", received)], "A", {"A", "B"})
        self.assertEqual(progress["blocks_sent"], 2)
        self.assertEqual(progress["blocks_seen"], 1)
        self.assertEqual(progress["blocks_missing"], 1)
        self.assertEqual(len(failures), 1)

    def test_missing_response_and_request_are_failures(self):
        request = {"event": "gossip_sent", "topic": "collect_request:ID", "value": {"kind": "monitor_graph"}}
        _, failures = monitor_progress([("A", request)], "A", {"A", "B"})
        self.assertTrue(failures)
        _, failures = monitor_progress([], "A", {"A", "B"})
        self.assertTrue(failures)


class SpeakerStartupTests(unittest.TestCase):
    def test_reads_published_measurements_from_graph_nodes(self):
        node = lambda *values: {"audio_measurements": {"speaker_start_ms": [{"at_ms": 1, "value": v} for v in values]}}
        graph = {"devices": {"pub": {}, "fast": node(640, 910), "slow": node(6000), "none": {}}}
        with patch("builtins.print"):
            result, failures = speaker_startup(graph, ["pub", "fast", "slow", "none"], "pub", 5000)
        self.assertEqual(sorted(failures), ["none", "slow"])
        self.assertEqual(result["measurements_ms"]["fast"], [640, 910])


class GraphAudioTests(unittest.TestCase):
    @staticmethod
    def node(**speaker):
        row = {"ssrc": 1, "packets": 1000, "late": 0, "missing_frames": 0, "jumps": 0,
               "longest_run_ms": 1500, "retry_requests": 0, "recovered": 0, "standby_recovered": 0, **speaker}
        return {"audio": {"callbacks": 9, "captures": [], "speakers": [row], "levels": {"speaker": {"peak_db": -20}}}}

    def test_reads_counters_and_meters_from_the_graph_node(self):
        failures = []
        row = graph_audio(self.node(missing_frames=3, retry_requests=10), False, failures)
        self.assertEqual(failures, [])
        self.assertTrue(row["audio_received"] and row["rendered_tone"])
        self.assertEqual((row["missing_frames"], row["retry_requests"], row["longest_run_ms"]), (3, 10, 1500))

    def test_short_listening_and_frequent_re_requests_fail(self):
        failures = []
        graph_audio(self.node(longest_run_ms=900, retry_requests=11), False, failures)
        self.assertEqual(failures, ["no 1000 ms of consecutive audio",
                                    "packet re-requests above 1% of received packets"])

    def test_test_loss_asks_for_recovery_instead_of_few_re_requests(self):
        failures = []
        graph_audio(self.node(retry_requests=40, recovered=30), False, failures, loss=2)
        self.assertEqual(failures, [])
        graph_audio(self.node(retry_requests=40), False, failures, loss=2)
        self.assertEqual(failures, ["no lost packet recovered with 2% test loss"])

    def test_missing_counters_and_silence_fail(self):
        failures = []
        graph_audio({}, False, failures)
        self.assertEqual(failures[0], "graph node has no audio counters")
        failures = []
        node = self.node()
        node["audio"]["levels"] = {}
        graph_audio(node, False, failures)
        self.assertEqual(failures, ["no tone measured at the native output"])


class StreamTeardownTests(unittest.IsolatedAsyncioTestCase):
    async def test_waits_until_all_devices_have_no_workers_or_connections(self):
        peers = [SimpleNamespace(id="A"), SimpleNamespace(id="B")]
        states = {"A": [{"workers": 1, "connections": 1}, {"workers": 0, "connections": 0}],
                  "B": [{"workers": 0, "connections": 0}, {"workers": 0, "connections": 0}]}
        async def sample(peer, _):
            return states[peer.id].pop(0)
        with patch("session_load_audio.probe", side_effect=sample), patch("session_load_audio.asyncio.sleep"):
            self.assertEqual(await check_stream_teardown(peers, timeout=5), [])

    async def test_unavailable_state_is_a_failure(self):
        async def unavailable(*_):
            raise RuntimeError("state unavailable")
        with patch("session_load_audio.probe", side_effect=unavailable):
            failures = await check_stream_teardown([SimpleNamespace(id="A")], timeout=0)
        self.assertIn("state unavailable", failures[0])


class OffAirGraphTests(unittest.TestCase):
    def test_any_stream_edge_fails_the_off_air_graph(self):
        graph = {"devices": {"A": {}, "B": {}},
                 "neighbour_graph": {"nodes": ["A", "B"], "edges": [{"a": "A", "b": "B", "route": "direct"}]},
                 "stream_graph": {"nodes": ["A", "B"], "edges": []}}
        self.assertEqual(check_session_graph(graph, {"A", "B"}, "A", on_air=False), [])
        graph["stream_graph"]["edges"].append({"provider": "A", "listener": "B"})
        self.assertIn("quiet graph already contains stream edges",
                      check_session_graph(graph, {"A", "B"}, "A", on_air=False))


class GraphDeadlineTests(unittest.IsolatedAsyncioTestCase):
    async def test_graph_collection_uses_the_supplied_limit(self):
        graph = {"devices": {"A": {}}, "neighbour_graph": {"nodes": ["A"], "edges": []},
                 "stream_graph": {"nodes": ["A"], "edges": []}}
        observed = []
        async def monitor(_requester, _expected, _path, **options):
            observed.append(options)
            return []
        async def read(_peers, _publisher, path):
            path.write_text("{}")
            return graph, {"A": []}, []
        with tempfile.TemporaryDirectory() as directory, \
             patch("session_load_audio.read_graphs", side_effect=read), \
             patch("session_load_audio.check_monitor_graph", side_effect=monitor):
            _, neighbours, failures = await collect_graphs([], SimpleNamespace(id="A"), None, Path(directory), "quiet", False, 2)
        self.assertEqual(neighbours, {"A": []})
        self.assertEqual(failures, [])
        self.assertEqual(observed[0]["deadline_s"], 2)
        self.assertGreater(observed[0]["max_ms"], 0)
        self.assertLessEqual(observed[0]["max_ms"], 2000)

    async def test_on_air_graph_is_retried_until_audio_is_sending(self):
        graph = {"devices": {"A": {}, "B": {}},
                 "neighbour_graph": {"nodes": ["A", "B"], "edges": [{"a": "A", "b": "B", "route": "direct"}]},
                 "stream_graph": {"nodes": ["A", "B"], "edges": []}}
        calls = []
        async def read(_peers, _publisher, path):
            calls.append(path)
            path.write_text("{}")
            if len(calls) == 2:
                graph["stream_graph"]["edges"].append({"provider": "A", "listener": "B", "open": True,
                                                         "held": False, "audio_sent": 1})
            return graph, {"A": ["B"], "B": ["A"]}, []
        with tempfile.TemporaryDirectory() as directory, \
             patch("session_load_audio.read_graphs", side_effect=read), \
             patch("session_load_audio.check_monitor_graph", return_value=[]):
            _, _, failures = await collect_graphs([], SimpleNamespace(id="A"), {"A": [], "B": []},
                                                   Path(directory), "on-air", True, 2)
            self.assertTrue((Path(directory) / "connections-on-air.json").exists())
        self.assertEqual(len(calls), 2)
        self.assertEqual(failures, [])

    async def test_on_air_graph_gives_standby_time_to_open(self):
        graph = {"devices": {"A": {}, "B": {"neighbours": ["A", "C"]}},
                 "neighbour_graph": {"nodes": ["A", "B"], "edges": [{"a": "A", "b": "B", "route": "direct"}]},
                 "stream_graph": {"nodes": ["A", "B"], "edges": [
                     {"provider": "A", "listener": "B", "open": True, "held": False, "audio_sent": 1}]}}
        calls = []
        async def read(_peers, _publisher, path):
            calls.append(path)
            path.write_text("{}")
            if len(calls) == 2:
                graph["stream_graph"]["edges"].append({"provider": "C", "listener": "B", "open": True,
                                                         "held": True, "audio_sent": 0})
            return graph, {"A": ["B"], "B": ["A"]}, []
        with tempfile.TemporaryDirectory() as directory, \
             patch("session_load_audio.read_graphs", side_effect=read), \
             patch("session_load_audio.check_monitor_graph", return_value=[]):
            _, _, failures = await collect_graphs([], SimpleNamespace(id="A"), {"A": [], "B": []},
                                                   Path(directory), "on-air", True, 2)
        self.assertEqual(len(calls), 2)
        self.assertEqual(failures, [])


if __name__ == "__main__":
    unittest.main()


class FrameProgressTests(unittest.TestCase):
    def test_counts_reports_and_listeners_by_their_active_streams(self):
        stream = lambda listener, open=True, held=False, sent=10: {
            "listener": listener, "open": open, "held": held, "audio_sent": sent}
        graph = {"coverage": {"reported": 4},
                 "stream_graph": {"edges": [stream("a"), stream("a", held=True), stream("b", sent=0),
                                            stream("c"), stream("c"), stream("d", open=False)]}}
        line = frame_progress("on-air", 3.25, graph, ["p", "a", "b", "c", "d"], "p")
        self.assertEqual(line, "on-air   3.2s: 4/5 Devices reported · audio to 1/4 listeners "
                               "(1 no stream, 1 two streams, 1 no audio yet)")
        self.assertEqual(frame_progress("on-air", 0, None, ["p"], "p"), "on-air   0.0s: no Monitor graph yet")


class MachineLoadTests(unittest.TestCase):
    def test_reads_cpu_and_memory_from_macos_top(self):
        from machine_load import describe, parse_top
        load = {}
        from machine_load import parse_vm_stat
        parse_top("CPU usage: 6.39% user, 10.77% sys, 82.82% idle", load)
        parse_top("PhysMem: 23G used (2463M wired, 6976M compressor), 364M unused.", load)
        parse_vm_stat("Mach Virtual Memory Statistics: (page size of 16384 bytes)\n"
                      "Pages free:                                    32768.\n"
                      "Pages stored in compressor:                   931792.\n"
                      "Pages occupied by compressor:                 393216.\n", 24 * 2**30, 2, load)
        self.assertEqual(describe(load), f"{MACHINE}: CPU 17% · memory 23.5/24.0 GB (6.0 GB compressed) · pressure warning")
        self.assertEqual(describe({}), "")

    def test_counter_line_carries_the_load(self):
        self.assertEqual(frame_progress("on-air", 1, None, ["p"], "p", "CPU 98%"),
                         "on-air   1.0s: no Monitor graph yet · CPU 98%")

    def test_test_processes_are_the_tree_below_this_one(self):
        from machine_load import add_cpu, describe_tree, descendants, parse_ps
        rows = parse_ps("  1     0  100   1:48.05 /sbin/launchd\n 10     1  200   0:01.00 python3\n"
                        " 11    10 2097152 1-00:00:03.00 /opt/otp/erts/bin/beam.smp\n"
                        " 12    11 1048576   0:01.00 ba_audio_engine\n"
                        " 13    10 2097152 1:00:00 /opt/otp/erts/bin/beam.smp\n 99     1  300  9:00.00 Safari\n")
        tree = descendants(rows, 10)
        self.assertEqual(sorted(row["pid"] for row in tree), [11, 12, 13])
        self.assertEqual([row["cpu_s"] for row in sorted(tree, key=lambda r: r["pid"])], [86403, 1, 3600])
        # Over 2 s: 11 used 1 s more, 12 is new (1 s since it started), 13 used 1.4 s more.
        add_cpu(tree, {11: 86402, 13: 3598.6}, 2)
        self.assertEqual(describe_tree(tree), "2 beam.smp 4.0 GB 120% · 1 ba_audio_engine 1.0 GB 50%")

    def test_vm_summary_spans_the_devices_newest_samples(self):
        from machine_load import describe_vms, newest_line
        vm = lambda count, mb, queue: {"vm": {"process_count": count, "total": mb * 2**20, "run_queue": queue}}
        self.assertEqual(describe_vms([vm(210, 38, 0), None, vm(530, 95, 12)]),
                         "BEAM processes 210–530 · memory 38–95 MB · run queue ≤12")
        self.assertEqual(describe_vms([None]), "")
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "A.vm.jsonl"
            path.write_text('{"n": 1}\n{"n": 2}\n{"n": 3')
            self.assertEqual(newest_line(path), {"n": 2})
            self.assertIsNone(newest_line(Path(directory) / "missing"))


class DeviceLogTests(unittest.IsolatedAsyncioTestCase):
    async def test_logger_lines_go_to_the_log_and_replies_are_queued(self):
        from session_device import start
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "device.log"
            script = "print('=ERROR REPORT==== engine exited'); print('{\"id\": \"A\"}'); print('later line')"
            device = await start(sys.executable, "-c", script, env=None, log=log)
            self.assertEqual(await device.read(), {"id": "A"})
            await device.process.wait()
            await device.reader
            self.assertEqual(log.read_text(), "=ERROR REPORT==== engine exited\nlater line\n")
            with self.assertRaises(RuntimeError):
                await device.read()
