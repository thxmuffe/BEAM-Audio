import unittest
from unittest.mock import patch
import tempfile
from pathlib import Path
import threading

from machine_load import cpu_seconds, cpu_percent, mac_line, tree, Devices, Sampler

VM_STAT = """Mach Virtual Memory Statistics: (page size of 16384 bytes)
Pages free:                               32768.
Pages active:                            524288.
Pages inactive:                          262144.
Pages wired down:                        196608.
File-backed pages:                       393216.
Pages occupied by compressor:            131072.
"""


class MachineLoadTests(unittest.TestCase):
    def test_mac_memory_uses_named_categories_not_total_minus_free(self):
        line = mac_line(70, VM_STAT, 24 * 2**30, 2)
        self.assertIn("CPU 70% · RAM 24.0 GiB", line)
        self.assertIn("VM active 8.0, inactive 4.0, wired 3.0, compressor 2.0, file-backed 6.0, free 0.5 GiB", line)
        self.assertIn("pressure warning", line)
        self.assertNotIn("23.5/24.0", line)
        compact = mac_line(70, VM_STAT, 24 * 2**30, 2, compact=True)
        self.assertEqual(compact, "CPU 70% · pressure warning · active 8.0G · compressed 2.0G")

    def test_cpu_uses_interval_deltas_and_handles_mach_counter_wrap(self):
        self.assertEqual(cpu_percent([100, 100], [140, 160], 1), 40)
        self.assertEqual(cpu_percent([2**32 - 10, 100], [10, 180], 1, 2**32), 20)
        self.assertIsNone(cpu_percent([100, 100], [100, 100], 1))

    def test_cpu_time_formats(self):
        self.assertEqual(cpu_seconds("1:02.50"), 62.5)
        self.assertEqual(cpu_seconds("2-01:00:00"), 2 * 86400 + 3600)

    def test_tree_takes_the_devices_and_what_they_started(self):
        ps = ("10 1 1000 0:01.00 /usr/bin/beam.smp -extra /tmp/home/device-1 X\n"
              "11 10 50 0:00.10 erl_child_setup 1024\n"
              "12 11 2000 0:02.00 /builds/Audio/ba_audio_engine\n"
              "13 1 9000 9:00.00 /Applications/Other.app/Other\n")
        names = {10: "/usr/lib/erlang/erts/bin/beam.smp", 11: "erl_child_setup", 12: "/builds/Audio/ba_audio_engine"}
        self.assertEqual([row["kind"] for row in tree(ps.replace("/usr/bin/beam.smp", "beamaudio.escript"), names, "/tmp/home")],
                         ["beam.smp", "erl_child_setup", "ba_audio_engine"])
        self.assertEqual([row["pid"] for row in tree(ps, names, pid=10)], [10, 11, 12])

    def test_new_process_lifetime_cpu_is_not_attributed_to_one_interval(self):
        device = Devices("/test")
        with patch("machine_load.output", side_effect=["1 beam.smp", "1 0 1000 0:20.0 beam /test",
                                                       "2 beam.smp", "2 0 1000 0:30.0 beam /test"]), \
             patch("machine_load.time.monotonic", side_effect=[1, 2]), \
             patch("machine_load.sys.platform", "darwin"):
            device.line()
            line = device.line()
        self.assertIn("CPU pending (new process baseline)", line)
        self.assertNotIn("CPU 0%", line)
        self.assertIn("GiB RSS", line)
        self.assertIn("shared pages may repeat", line)

    def test_idle_helper_is_only_hidden_from_compact_output(self):
        device = Devices("/test")
        with patch("machine_load.output", side_effect=["1 inet_gethost", "1 0 1000 0:00.0 inet_gethost /test",
                                                       "1 inet_gethost", "1 0 1000 0:00.0 inet_gethost /test"]), \
             patch("machine_load.time.monotonic", side_effect=[1, 2]), \
             patch("machine_load.sys.platform", "darwin"):
            device.line()
            detail = device.line()
        self.assertIn("inet_gethost", detail)
        self.assertEqual(device.compact, "")

    def test_background_sampling_runs_while_test_waits_and_stops_cleanly(self):
        seen, lines = threading.Event(), []
        def emit(line):
            lines.append(line)
            seen.set()
        with tempfile.TemporaryDirectory() as directory, \
             patch.dict("os.environ", {}, clear=True), \
             patch("machine_load.Machine") as machine, patch.object(Devices, "line", return_value="RSS sample"):
            machine.return_value.line.return_value = "CPU sample"
            machine.return_value.compact = "CPU short"
            machine.return_value.total_gib = 24
            with Sampler(emit=emit, log=Path(directory) / "resources.log") as sampler:
                self.assertTrue(seen.wait(3), "sampler did not run independently")
            self.assertFalse(sampler.thread.is_alive())
            log = (Path(directory) / "resources.log").read_text()
            self.assertIn("CPU sample", log)
            self.assertIn("RSS sample", log)
            self.assertTrue(any("CPU short" in line for line in lines))
            self.assertFalse(any("CPU sample" in line or "RSS sample" in line for line in lines))
            self.assertEqual(sum("Resources:" in line for line in lines), 1)

    def test_runner_marker_prevents_a_second_sampler(self):
        with patch.dict("os.environ", {"BA_TEST_RESOURCE_SAMPLER": "1"}):
            with Sampler() as sampler:
                self.assertIsNone(sampler.thread)


if __name__ == "__main__":
    unittest.main()
