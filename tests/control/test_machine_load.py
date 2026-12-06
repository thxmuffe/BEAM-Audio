import unittest

from machine_load import cpu_seconds, mac_line, tree

VM_STAT = """Mach Virtual Memory Statistics: (page size of 16384 bytes)
Pages free:                               32768.
Pages occupied by compressor:            131072.
"""
TOP = "CPU usage: 10.0% user, 5.0% sys, 85.0% idle\nCPU usage: 50.0% user, 20.0% sys, 30.0% idle\n"


class MachineLoadTests(unittest.TestCase):
    def test_mac_line_uses_the_last_cpu_sample(self):
        self.assertEqual(mac_line(TOP, VM_STAT, 24 * 2**30, 2),
                         "Mac: CPU 70% · memory 23.5/24.0 GB (2.0 GB compressed) · pressure warning")

    def test_cpu_time_formats(self):
        self.assertEqual(cpu_seconds("1:02.50"), 62.5)
        self.assertEqual(cpu_seconds("2-01:00:00"), 2 * 86400 + 3600)

    def test_tree_takes_the_devices_and_what_they_started(self):
        ps = ("10 1 1000 0:01.00 /usr/bin/beam.smp -extra /tmp/home/device-1 X\n"
              "11 10 50 0:00.10 erl_child_setup 1024\n"
              "12 11 2000 0:02.00 /builds/CLI/ba_audio_engine\n"
              "13 1 9000 9:00.00 /Applications/Other.app/Other\n")
        names = {10: "/usr/lib/erlang/erts/bin/beam.smp", 11: "erl_child_setup", 12: "/builds/CLI/ba_audio_engine"}
        self.assertEqual([row["kind"] for row in tree(ps.replace("/usr/bin/beam.smp", "beamaudio.escript"), names, "/tmp/home")],
                         ["beam.smp", "erl_child_setup", "ba_audio_engine"])


if __name__ == "__main__":
    unittest.main()
