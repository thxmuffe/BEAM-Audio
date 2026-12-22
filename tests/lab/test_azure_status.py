"""Post-placement diagnostics and the read-only VM probe; no Azure calls."""
import base64
from contextlib import redirect_stdout, redirect_stderr
import gzip
import importlib.util
import io
import json
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import azure as lab

spec = importlib.util.spec_from_file_location("status_probe", Path(__file__).parent / "azure/status.py")
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)


def setUpModule():
    # A missing mock must fail locally, even on a machine signed in to Azure.
    for target in ("subprocess.Popen", "urllib.request.urlopen"):
        guard = patch(target, side_effect=AssertionError(f"Unexpected external call to {target}"))
        guard.start()
        unittest.addModuleCleanup(guard.stop)


class DiagnosticsTest(unittest.TestCase):
    def run_work(self, count):
        lab.work(SimpleNamespace(devices=count, add=None, what_if=False), "az", "sub", "group", "region")

    def test_empty_diagnostics_print_once(self):
        out = io.StringIO()
        with patch.object(lab, "host_vms", return_value=[]), patch.object(lab, "lab_vms", return_value=[]), redirect_stdout(out):
            self.assertEqual(lab.device_diagnostics("az", []), [])
        self.assertEqual(out.getvalue().strip(), "No Device VMs remain.")

    def test_capacity_error_names_size_and_region(self):
        error = "SkuNotAvailable: 'Capacity Restrictions: Standard_D2_v3' is currently not available in location 'SwedenCentral'."
        with patch.object(lab.subprocess, "run", return_value=SimpleNamespace(returncode=1, stderr=error)):
            with self.assertRaisesRegex(RuntimeError, "^Standard_D2_v3 is unavailable in SwedenCentral"):
                lab.command(["az", "deployment", "group", "create"])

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
            args = SimpleNamespace(devices=None, add=5, add_limit=None, what_if=False)
            with patch.object(lab, "command", return_value=SimpleNamespace(stdout=exists)), \
                 patch.object(lab, "entry_points", return_value={n: "" for n in range(current)}), \
                 patch.object(lab, "work_group") as change, patch.object(lab, "device_diagnostics", return_value=[]), \
                 redirect_stdout(io.StringIO()):
                lab.work(args, "az", "sub", "group", "region")
            self.assertEqual(args.devices, total)
            change.assert_called_once()

    def test_status_reports_devices_and_memory_for_both_vm_modes(self):
        packed = {"name": "ba-dev-1", "ip": "10.0.0.1"}
        single = {"name": "ba-dev-2", "ip": "10.0.0.2"}
        data = dict(up="1", waiting="", memory_percent=40)
        out = io.StringIO()
        with patch.object(lab, "host_vms", return_value=[packed]), \
             patch.object(lab, "lab_vms", return_value=[single]), \
             patch.object(lab, "run_host_status", return_value=data) as read, redirect_stdout(out):
            lab.lab_status("az", [])
        self.assertIn("memory 40 %", out.getvalue())
        self.assertNotIn("CPU", out.getvalue())
        self.assertEqual([call.args[-1] for call in read.call_args_list], [0, 2])


class ProbeTest(unittest.TestCase):
    def test_probe_sends_device_status_in_compressed_protocol(self):
        out = io.StringIO()
        with patch.object(probe, "read_status", return_value={"up": "1-12"}), redirect_stdout(out):
            probe.main()
        prefix, encoded = out.getvalue().strip().split("=", 1)
        self.assertEqual(prefix, "LAB_STATUS")
        self.assertEqual(json.loads(gzip.decompress(base64.b64decode(encoded))), dict(up="1-12"))


class VerbsTest(unittest.TestCase):
    def test_verb_words_are_their_switches_but_not_a_switchs_value(self):
        self.assertEqual(lab.verbs(["status"]), ["--status"])
        self.assertEqual(lab.verbs(["status", "--all"]), ["--status", "--all"])
        self.assertEqual(lab.verbs(["--region", "northeurope", "devices", "50", "--what-if"]),
                         ["--region", "northeurope", "--devices", "50", "--what-if"])
        self.assertEqual(lab.verbs(["list"]), ["--list"])
        self.assertEqual(lab.verbs(["devices", "5", "region", "northeurope"]), ["--devices", "5", "--region", "northeurope"])
        self.assertEqual(lab.verbs(["--resource-group", "list", "status"]), ["--resource-group", "list", "--status"])

    def test_regions_query_selected_subscription_and_size(self):
        output = io.StringIO()
        with patch.object(lab, "command", return_value=SimpleNamespace(stdout='["WestUS","westus"]')) as run, redirect_stdout(output):
            lab.list_regions("az", "trial", False)
        args = run.call_args.args[0]
        self.assertEqual(args[args.index("--subscription")+1], "trial")
        self.assertIn("--size", args)
        self.assertEqual(output.getvalue().splitlines()[1:], ["westus"])


if __name__ == "__main__":
    unittest.main()
