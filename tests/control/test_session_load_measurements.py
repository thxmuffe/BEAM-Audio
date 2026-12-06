import unittest
import tempfile
from types import SimpleNamespace
from unittest.mock import patch

from session_load_audio import check_session_graph, check_stream_teardown, collect_graphs, monitor_progress, summarize
from pathlib import Path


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


class StatusAudioTimingTests(unittest.TestCase):
    def test_failed_request_is_compared_between_successful_counter_samples(self):
        def sample(at, state, late):
            return {"event": "sample", "at_us": at,
                    "native_timing": {"status": {"state": state}},
                    "status": {"speakers": [{"ssrc": 1, "packets": 1, "late": late}]}, "levels": {}}
        rows = summarize([sample(1, "ok", 0), sample(2, "error", 0), sample(3, "ok", 1)], [], True)
        self.assertEqual(rows["status_audio_intervals"]["failed_status_intervals"], 1)
        self.assertEqual(rows["status_audio_intervals"]["failed_status_intervals_with_audio_events"], 1)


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
