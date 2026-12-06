import unittest

from session_load_audio import monitor_progress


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


if __name__ == "__main__":
    unittest.main()
