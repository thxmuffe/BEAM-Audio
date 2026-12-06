import unittest

from session_graph import check_graph, check_joined, check_on_air, check_streams_closed

CLOCK = {"synchronized": True, "ntp_readings": 1}


def graph(links, reports=None, names=None, missing=()):
    """A collected graph: links as (a, b, route); every Device reported with a neighbour and a clock."""
    nodes = sorted({d for a, b, _ in links for d in (a, b)})
    reports = reports if reports is not None else {d: {"neighbours": ["w", "x", "y", "z"], "clock": CLOCK} for d in nodes}
    return {"names": names if names is not None else {d: d.upper() for d in nodes},
            "devices": reports, "coverage": {"missing": list(missing), "reported": len(reports)},
            "neighbour_graph": {"edges": [{"a": a, "b": b, "route": r} for a, b, r in links]}}


def failed(checks):
    return {name: details for name, passed, details in checks if not passed}


class CheckGraphTests(unittest.TestCase):
    def test_a_connected_session_passes(self):
        self.assertEqual(failed(check_graph(graph([("a", "b", "direct"), ("b", "c", "direct")]), 3)), {})

    def test_relayed_links_do_not_count_as_udp(self):
        problems = failed(check_graph(graph([("a", "b", "direct"), ("b", "c", "server")]), 3))
        self.assertEqual(list(problems), ["Devices reachable over UDP"])
        self.assertIn("not reached: C", problems["Devices reachable over UDP"])

    def test_missing_reports_and_lonely_devices_are_named(self):
        g = graph([("a", "b", "direct")], missing=["c"])
        g["names"]["c"] = "C"
        g["devices"]["b"]["neighbours"] = []
        problems = failed(check_graph(g, 3))
        self.assertIn("no report from C", problems["Devices reported to the Monitor"])
        self.assertEqual(problems["Devices with neighbours"], ["no neighbours: B"])
        self.assertNotIn("Devices in the Session", problems)

    def test_clock_problems_are_named(self):
        g = graph([("a", "b", "direct")])
        g["devices"]["a"]["clock"] = {**CLOCK, "error": "timeout"}
        del g["devices"]["b"]["clock"]
        self.assertEqual(failed(check_graph(g, 2))["Clocks synchronized"],
                         ["A: last time-server read failed: timeout", "B: no clock in its report"])

    def test_joined_needs_only_presence_and_a_neighbour(self):
        g = graph([("a", "b", "direct"), ("b", "c", "server")])
        del g["devices"]["a"]["clock"]
        self.assertEqual(failed(check_joined(g, 3)), {})
        g["devices"]["c"]["neighbours"] = []
        self.assertEqual(list(failed(check_joined(g, 3))), ["Devices with neighbours"])

    def test_an_empty_graph_fails_every_check(self):
        self.assertEqual(len(failed(check_graph({"names": {}, "devices": {}, "neighbour_graph": {"edges": []}}, 2))), 6)

    def test_neighbour_search_must_reach_the_target(self):
        links = [(a, b, "direct") for a, b in zip("abcde", "bcdea")]
        g = graph(links)
        g["devices"]["c"]["neighbours"] = ["a", "b"]
        self.assertEqual(failed(check_graph(g, 5))["Neighbour search converged (4 each)"], ["below 4 neighbours: C: 2"])
        # A Session of three can give each Device only two.
        small = graph([("a", "b", "direct"), ("b", "c", "direct")],
                      reports={d: {"neighbours": ["p", "q"], "clock": CLOCK} for d in "abc"})
        self.assertEqual(failed(check_graph(small, 3)), {})


SPEAKER = {"ssrc": 7, "packets": 90, "late": 0, "missing_frames": 0, "jumps": 0, "longest_run_ms": 1500,
           "retry_requests": 0, "recovered": 0, "standby_recovered": 0}
CAPTURE = {"ssrc": 7, "sent": 90, "send_errors": 0, "overruns": 0, "jumps": 0, "retransmits": 0}


def on_air_graph(streams, listening=("b", "c")):
    """Publisher a; streams as (provider, listener, open, held); listeners playing the tone."""
    devices = {"a": {"audio": {"callbacks": 40, "speakers": [], "captures": [CAPTURE], "levels": {}}}}
    for d in listening:
        devices[d] = {"audio": {"callbacks": 40, "speakers": [SPEAKER], "captures": [],
                                "levels": {"speaker": {"peak_db": -12.0, "rms_db": -20.0, "meter_age_ms": 40}}},
                      "audio_measurements": {"speaker_start_ms": [{"at_ms": 1, "value": 600}]}}
    return {"names": {}, "devices": devices, "stats": {"open_streams": sum(1 for s in streams if s[2])},
            "stream_graph": {"edges": [{"provider": p, "listener": l, "open": o, "held": h} for p, l, o, h in streams]}}


class OnAirTests(unittest.TestCase):
    def test_every_listener_playing_over_an_open_path_passes(self):
        g = on_air_graph([("a", "b", True, False), ("b", "c", True, False)])
        self.assertEqual(failed(check_on_air(g, "a", ["b", "c"])), {})

    def test_held_or_closed_streams_do_not_reach(self):
        g = on_air_graph([("a", "b", True, False), ("b", "c", True, True), ("a", "c", False, False)])
        self.assertEqual(failed(check_on_air(g, "a", ["b", "c"]))["Open audio path to every listener"],
                         ["1/2 listeners reached", "not reached: c"])

    def test_a_silent_listener_is_named(self):
        g = on_air_graph([("a", "b", True, False), ("a", "c", True, False)], listening=("b",))
        problems = failed(check_on_air(g, "a", ["b", "c"]))
        self.assertIn("c: graph node has no audio counters", problems["Publisher sending, listeners playing"])
        self.assertEqual(problems["Speaker startup measured"], ["no measurement: c"])

    def test_streams_closed(self):
        self.assertEqual(failed(check_streams_closed(on_air_graph([]))), {})
        self.assertIn("No audio streams", failed(check_streams_closed(on_air_graph([("a", "b", False, True)]))))


if __name__ == "__main__":
    unittest.main()
