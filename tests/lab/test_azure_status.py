"""Post-placement diagnostics and the read-only Linux CPU probe; no Azure calls."""
import base64
from contextlib import redirect_stdout, redirect_stderr
import gzip
import importlib.util
import io
import json
import random
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import azure as lab

spec = importlib.util.spec_from_file_location("status_probe", Path(__file__).parent / "azure/status.py")
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)


class DiagnosticsTest(unittest.TestCase):
    def run_work(self, count):
        lab.work(SimpleNamespace(devices=count, add=None, what_if=False), "az", "sub", "group", "region")

    def test_device_changes_and_zero_end_with_list_then_status(self):
        for count in (12, 0):
            calls = []
            with patch.object(lab, "work_group", side_effect=lambda *a: calls.append("change")), \
                 patch.object(lab, "list_entry_points", side_effect=lambda *a: calls.append("list")), \
                 patch.object(lab, "lab_status", side_effect=lambda *a: calls.append("status")), \
                 redirect_stdout(io.StringIO()):
                self.run_work(count)
            self.assertEqual(calls, ["change", "list", "status"])

    def test_failed_change_keeps_its_error_and_attempts_both_diagnostics(self):
        with patch.object(lab, "work_group", side_effect=RuntimeError("placement failed")), \
             patch.object(lab, "list_entry_points", side_effect=RuntimeError("list failed")) as listing, \
             patch.object(lab, "lab_status") as status, \
             redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            with self.assertRaisesRegex(RuntimeError, "^placement failed$"):
                self.run_work(12)
            listing.assert_called_once()
            status.assert_called_once()

    def test_failed_list_does_not_skip_status(self):
        with patch.object(lab, "work_group"), \
             patch.object(lab, "list_entry_points", side_effect=RuntimeError("list failed")), \
             patch.object(lab, "lab_status") as status, \
             redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            with self.assertRaisesRegex(RuntimeError, "post-change device list"):
                self.run_work(12)
            status.assert_called_once()

    def test_non_device_commands_do_not_get_extra_diagnostics(self):
        with patch.object(lab, "work_group"), patch.object(lab, "device_diagnostics") as diagnostics:
            self.run_work(None)
            diagnostics.assert_not_called()

    def test_add_sets_the_total_to_the_current_count_plus_n(self):
        for exists, current, total in (("true", 3, 8), ("false", 0, 5)):
            args = SimpleNamespace(devices=None, add=5, what_if=False)
            with patch.object(lab, "command", return_value=SimpleNamespace(stdout=exists)), \
                 patch.object(lab, "entry_points", return_value={n: "" for n in range(current)}), \
                 patch.object(lab, "work_group") as change, patch.object(lab, "device_diagnostics", return_value=[]), \
                 redirect_stdout(io.StringIO()):
                lab.work(args, "az", "sub", "group", "region")
            self.assertEqual(args.devices, total)
            change.assert_called_once()

    def test_status_reports_cpu_load_and_cores_for_both_vm_modes(self):
        packed = {"name": "ba-dev-1", "ip": "10.0.0.1"}
        single = {"name": "ba-dev-2", "ip": "10.0.0.2"}
        data = dict(up="1", waiting="", memory_percent=40, cpu_percent=80,
                    load_average=[3, 2, 1], cpu_count=2)
        out = io.StringIO()
        with patch.object(lab, "host_vms", return_value=[packed]), \
             patch.object(lab, "lab_vms", return_value=[single]), \
             patch.object(lab, "run_host_status", return_value=data) as read, redirect_stdout(out):
            lab.lab_status("az", [])
        self.assertIn("CPU 80.0 %, load 1/5/15m 3.00/2.00/1.00 (2 CPUs)", out.getvalue())
        self.assertEqual([call.args[-1] for call in read.call_args_list], [0, 2])


class ProbeTest(unittest.TestCase):
    def test_linux_cpu_accounting_excludes_duplicate_guest_times(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "stat"
            path.write_text("cpu 100 20 50 200 30 10 5 3 40 2\ncpu0 0\n")
            self.assertEqual(probe.cpu_times(path), (418, 230))
        self.assertEqual(probe.cpu_percent((1000, 700), (1100, 720)), 80.0)
        self.assertEqual(probe.cpu_percent((1000, 700), (1000, 700)), 0.0)

    def test_probe_preserves_device_status_in_compressed_protocol(self):
        out = io.StringIO()
        with patch.object(probe, "read_status", return_value={"up": "1-12"}), \
             patch.object(probe, "cpu_times", side_effect=[(1000, 700), (1100, 720)]), \
             patch.object(probe.time, "sleep"), patch.object(probe.os, "cpu_count", return_value=2), \
             patch.object(probe.os, "getloadavg", return_value=(3, 2, 1)), \
             patch.object(probe, "resource_history", return_value=[]), redirect_stdout(out):
            probe.main()
        prefix, encoded = out.getvalue().strip().split("=", 1)
        self.assertEqual(prefix, "LAB_STATUS")
        self.assertEqual(json.loads(gzip.decompress(base64.b64decode(encoded))),
                         dict(up="1-12", cpu_percent=80.0, cpu_count=2, load_average=[3, 2, 1], resource_samples=[]))

    def test_sampler_keeps_sampling_without_device_operations_and_bounds_history(self):
        out = io.StringIO()
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "resources.json"
            # Stop the service loop after 65 samples, without waiting in real time.
            with patch.object(probe.time, "sleep", side_effect=[None] * 65 + [KeyboardInterrupt]), \
                 patch.object(probe.time, "monotonic", side_effect=range(200)), \
                 patch.object(probe, "cpu_times", side_effect=[(n * 100, n * 20) for n in range(66)]), \
                 patch.object(probe, "memory_percent", return_value=42.5), redirect_stdout(out):
                with self.assertRaises(KeyboardInterrupt):
                    probe.sample_forever(path)
            rows = probe.resource_history(path)
            self.assertEqual(len(rows), 60)
            self.assertTrue(all(row[2:] == [80.0, 42.5] for row in rows))
            self.assertEqual(len(out.getvalue().splitlines()), 65)
            self.assertFalse(path.with_suffix(".tmp").exists())

    def test_summary_weights_cpu_by_actual_sample_duration(self):
        out = io.StringIO()
        with redirect_stdout(out):
            lab.print_resource_history([["first", 1, 0, 40], ["second", 3, 100, 50]])
        self.assertIn("average 75.0 %, peak 100.0 % over 4.0s; peak memory 50.0 %", out.getvalue())
        self.assertIn("second CPU 100.0 %, memory 50.0 %, interval 3.000s", out.getvalue())

    def test_large_history_fits_azure_output_without_removing_device_state(self):
        rng = random.Random(1)
        noise = lambda n: "".join(rng.choices("abcdefghijklmnopqrstuvwxyz0123456789", k=n))
        devices = {"1": {"diagnostic": noise(1800)}}
        rows = [[noise(40), 1, n * 1.3717, 40 + n / 100] for n in range(60)]
        out = io.StringIO()
        with patch.object(probe, "read_status", return_value={"devices": devices}), \
             patch.object(probe, "resource_history", return_value=rows), \
             patch.object(probe, "cpu_times", side_effect=[(100, 20), (200, 40)]), \
             patch.object(probe.time, "sleep"), redirect_stdout(out):
            probe.main()
        encoded = out.getvalue().strip().split("=", 1)[1]
        status = json.loads(gzip.decompress(base64.b64decode(encoded)))
        self.assertLessEqual(len(encoded), 3000)
        self.assertEqual(status["devices"], devices)
        self.assertGreater(status["resource_samples_omitted"], 0)
        self.assertEqual(len(status["resource_samples"]) + status["resource_samples_omitted"], 60)


if __name__ == "__main__":
    unittest.main()


class VerbsTest(unittest.TestCase):
    def test_verb_words_are_their_switches_but_not_a_switchs_value(self):
        self.assertEqual(lab.verbs(["status"]), ["--status"])
        self.assertEqual(lab.verbs(["status", "--all"]), ["--status", "--all"])
        self.assertEqual(lab.verbs(["--region", "northeurope", "devices", "50", "--what-if"]),
                         ["--region", "northeurope", "--devices", "50", "--what-if"])
        self.assertEqual(lab.verbs(["list"]), ["--list"])
        self.assertEqual(lab.verbs(["--resource-group", "list", "status"]), ["--resource-group", "list", "--status"])

    def test_help_lists_ten_recommended_regions(self):
        text = lab.regions_help()
        self.assertEqual(len(lab.REGIONS), 10)
        self.assertTrue(all(name in text for name in lab.REGIONS))
