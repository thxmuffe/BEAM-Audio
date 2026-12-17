"""Optional traffic assertions, without starting Devices or using the network."""
import importlib.util
from pathlib import Path
import unittest
import tempfile
import json
import socket
from unittest.mock import patch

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


class AudioCleanupTest(unittest.TestCase):
    def run_phase(self, playing=True, stop=True, enable=True, raises=False):
        calls = []
        def step(name, *args):
            calls.append(name)
            if name.endswith("on air"):
                return enable
            if name.endswith("off air"):
                return stop
            return True
        def graph(kind):
            calls.append(kind)
            if kind == "playing":
                if raises:
                    raise RuntimeError("collection failed")
                return playing
            return True
        return calls, lambda: load.audio_phase(step, graph, "device-16", "5s", 0)

    def test_graph_failure_still_stops_audio_and_checks_silence(self):
        calls, run = self.run_phase(playing=False)
        self.assertFalse(run())
        self.assertEqual(calls, ["device-16 on air", "playing", "device-16 off air", "silent"])

    def test_exception_still_stops_audio(self):
        calls, run = self.run_phase(raises=True)
        with self.assertRaises(RuntimeError):
            run()
        self.assertIn("device-16 off air", calls)

    def test_failed_off_air_kills_only_publisher(self):
        calls, run = self.run_phase(stop=False)
        self.assertFalse(run())
        self.assertIn("device-16 kill after failed off air", calls)

    def test_failed_enable_still_attempts_off_air(self):
        calls, run = self.run_phase(enable=False)
        self.assertFalse(run())
        self.assertIn("device-16 off air", calls)

    def test_success_stops_audio_and_checks_silence(self):
        calls, run = self.run_phase()
        self.assertTrue(run())
        self.assertEqual(calls[-2:], ["device-16 off air", "silent"])

    def test_change_publisher_checks_playing_after_each_change(self):
        calls = []
        step = lambda name, *args: calls.append(name) or True
        graph = lambda kind: calls.append(kind) or True
        self.assertTrue(load.audio_phase(step, graph, "device-16", "5s", 0, "device-15"))
        self.assertEqual(calls, ["device-16 on air", "playing", "device-15 on air", "playing",
                                 "device-16 off air", "playing", "device-15 off air", "silent"])

    def test_change_publisher_failure_still_stops_both(self):
        calls = []
        step = lambda name, *args: calls.append(name) or True
        graph = lambda kind: calls.append(kind) or kind != "playing" or calls.count("playing") < 2
        self.assertFalse(load.audio_phase(step, graph, "device-16", "5s", 0, "device-15"))
        self.assertEqual(calls[-3:], ["device-16 off air", "device-15 off air", "silent"])

    def test_generated_settings_use_local_time_server_and_native_tone(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "session-load.config"
            load.write_local_settings(path, 12345)
            settings = path.read_text()
            self.assertIn('clock_reference => {ntp,"127.0.0.1",12345}', settings)
            self.assertIn('broadcast_capture_source => <<"synth">>', settings)
            self.assertIn('audio_output => null', settings)


class StepReplyTest(unittest.TestCase):
    def test_kill_list_reply_is_not_parsed_as_a_check_object(self):
        self.assertEqual({}, load.step_object('[{"device":"device-16","state":"killed"}]'))
        self.assertEqual({"checks": []}, load.step_object('{"checks":[]}'))
        self.assertEqual({}, load.step_object('not json'))


class PreviousServicesTest(unittest.TestCase):
    def test_dead_services_with_stale_ready_file_can_be_cleaned(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            ready = home / "services.json"
            with socket.socket() as tcp, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
                tcp.bind(("127.0.0.1", 0))
                udp.bind(("127.0.0.1", 0))
                ports = {"reception_port": tcp.getsockname()[1], "sntp_port": udp.getsockname()[1]}
            ready.write_text(json.dumps(ports))
            load.stop_previous_services(home)
            self.assertFalse(ready.exists())
            self.assertTrue((home / "stop-services").exists())

    def test_running_reception_is_not_treated_as_stale(self):
        with socket.socket() as server:
            server.bind(("127.0.0.1", 0))
            server.listen()
            ports = {"reception_port": server.getsockname()[1], "sntp_port": 0}
            self.assertFalse(load.fixture_ports_free(ports))

    def test_running_time_server_prevents_cleanup(self):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
            udp.bind(("127.0.0.1", 0))
            ports = {"reception_port": 12345, "sntp_port": udp.getsockname()[1]}
            self.assertFalse(load.fixture_ports_free(ports))

    def test_unresponsive_services_retain_state(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            ready = home / "services.json"
            ready.write_text('{"reception_port": 12345, "sntp_port": 12346}')
            with patch.object(load, "fixture_ports_free", return_value=False), patch.object(load.time, "sleep"):
                with self.assertRaisesRegex(RuntimeError, "Previous test services did not stop"):
                    load.stop_previous_services(home)
            self.assertTrue(ready.exists())


if __name__ == "__main__":
    unittest.main()
