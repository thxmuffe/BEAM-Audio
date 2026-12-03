"""lab-host starts and stops Devices to match its target, gated by memory use.

A fake Device is a file in a folder, and memory is a fake /proc/meminfo, so this
runs anywhere; the real units are ba-device@N under systemd."""
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest

PATH = Path(__file__).resolve().parent / "lab-host"
loader = importlib.machinery.SourceFileLoader("lab_host", str(PATH))
lab_host = importlib.util.module_from_spec(importlib.util.spec_from_loader("lab_host", loader))
loader.exec_module(lab_host)


class LabHostTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        base = Path(self.temp.name)
        (base / "up").mkdir()
        self.saved = dict(os.environ)
        os.environ.update(
            LAB_HOST_DIR=str(base / "state"), LAB_HOST_DEVICES=str(base / "devices"), LAB_HOST_MEMINFO=str(base / "meminfo"),
            LAB_HOST_START=f"touch {base}/up/{{n}}", LAB_HOST_STOP=f"rm {base}/up/{{n}}",
            LAB_HOST_ACTIVE=f"test -f {base}/up/{{n}}", LAB_HOST_LIMIT="65")
        self.base = base
        self.memory(30)

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self.saved)
        self.temp.cleanup()

    def memory(self, percent):
        (self.base / "meminfo").write_text(
            f"MemTotal:       1000000 kB\nMemFree: 1 kB\nMemAvailable:   {1000000 - percent * 10000} kB\n")

    def up(self):
        return sorted(int(p.name) for p in (self.base / "up").iterdir())

    def status(self):
        return json.loads((self.base / "state/status.json").read_text())

    def test_ranges(self):
        self.assertEqual(lab_host.parse_numbers("1-3, 7,2"), [1, 2, 3, 7])
        self.assertEqual(lab_host.format_numbers([1, 2, 3, 7, 9, 10]), "1-3,7,9-10")
        for bad in ("0", "5-3", "x"):
            with self.assertRaises(ValueError):
                lab_host.parse_numbers(bad)

    def test_starts_one_at_a_time_up_to_the_target(self):
        lab_host.main(["lab-host", "set", "1-3"])
        self.assertEqual(lab_host.tick(), 1)
        self.assertEqual(self.up(), [1])
        self.assertEqual(lab_host.tick(), 2)
        self.assertEqual(lab_host.tick(), 3)
        self.assertIsNone(lab_host.tick())
        self.assertEqual(self.up(), [1, 2, 3])
        self.assertEqual(self.status()["up"], "1-3")
        self.assertEqual(self.status()["waiting"], "")

    def test_waits_while_memory_is_over_the_limit(self):
        lab_host.main(["lab-host", "set", "1-3"])
        lab_host.tick()
        self.memory(66)
        self.assertIsNone(lab_host.tick())
        self.assertEqual(self.up(), [1])
        self.assertEqual(self.status()["waiting"], "2-3")
        self.assertEqual(self.status()["memory_percent"], 66.0)
        self.memory(64)
        self.assertEqual(lab_host.tick(), 2)

    def test_stops_the_highest_numbers_first_without_regard_to_memory(self):
        lab_host.main(["lab-host", "set", "1-4"])
        for _ in range(4):
            lab_host.tick()
        self.memory(90)
        lab_host.main(["lab-host", "set", "1-2"])
        lab_host.tick()
        self.assertEqual(self.up(), [1, 2])
        self.assertEqual(self.status()["up"], "1-2")

    def test_a_gap_and_a_failed_start_are_reported(self):
        lab_host.main(["lab-host", "set", "2,5"])
        self.assertEqual(lab_host.tick(), 2)
        os.environ["LAB_HOST_START"] = "echo no >&2; false"
        self.assertIsNone(lab_host.tick())
        self.assertIn("could not start 5", self.status()["error"])
        self.assertEqual(self.status()["waiting"], "5")

    def test_a_restart_finds_the_running_devices(self):
        lab_host.main(["lab-host", "set", "1-2"])
        lab_host.tick()
        (self.base / "state/known.json").unlink()   # the record is lost; Device 1 still runs
        self.assertEqual(lab_host.tick(), 2)
        self.assertEqual(self.up(), [1, 2])

    def test_status_reports_what_each_running_device_says_about_itself(self):
        (self.base / "devices/1").mkdir(parents=True)
        (self.base / "devices/1/lab-status.json").write_text('{"state":"authorized","connected":3,"heard":[]}')
        lab_host.main(["lab-host", "set", "1-2"])
        lab_host.tick()
        lab_host.tick()
        self.assertEqual(self.status()["devices"], {"1": {"state": "authorized", "connected": 3},
                                                   "2": {"state": None, "connected": 0}})

    def test_status_before_the_first_pass_is_empty(self):
        self.assertEqual(lab_host.read("status.json", "{}"), "{}")


if __name__ == "__main__":
    unittest.main()
