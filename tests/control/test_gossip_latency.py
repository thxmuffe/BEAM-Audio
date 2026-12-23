"""Small recorder fixtures, without launching a Session."""
import unittest
from gossip_latency import summary


class GossipLatencyTest(unittest.TestCase):
    def setUp(self):
        self.events = {
            "a": [("x", "published", 1000, 2)],
            "b": [("x", "received", 1200, 1), ("x", "forwarded", 1400, 1)],
            "c": [("x", "received", 3100, 1), ("x", "duplicate", 3700, 1)],
        }
        self.data = dict(events=self.events, devices=3, messages=1)

    def test_delivery_excludes_publisher_and_counts_duplicates_separately(self):
        result = summary(self.data)
        self.assertEqual(result["ms"][50]["median"], .2)
        self.assertEqual(result["ms"][100]["median"], 2.1)
        self.assertEqual((result["copies"], result["duplicates"]), (3, 1))

    def test_missing_first_receipt_cannot_be_hidden_by_a_duplicate(self):
        self.events["c"].pop(0)
        result = summary(self.data)
        self.assertEqual(result["missing"], {"x": ["c"]})
        self.assertNotIn(100, result["ms"])

    def test_wrong_record_with_equal_counts_is_detected(self):
        self.events["b"][0] = ("y", "received", 1200, 1)
        with self.assertRaisesRegex(AssertionError, "without publication"):
            summary(self.data)


if __name__ == "__main__":
    unittest.main()
