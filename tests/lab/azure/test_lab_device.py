"""The lab's launcher and setup script: a numbered Device (lab-device N) gets its own
name, state, identity and web port; the setup script keeps the one-Device-per-VM
behaviour and adds the several-Devices mode (lab-host). The real units run on a VM."""
from pathlib import Path
import os
import re
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent


def render(numbers):
    text = (HERE / "device-init.sh").read_text()
    for name, value in (("RELEASE_URL", "u"), ("RELEASE_SHA256", "h"), ("COUNT", "5"), ("NUMBERS", numbers), ("LAB_NAME", "Azure"),
                        ("SETTINGS", "e30=")):
        text = text.replace(f"@{name}@", f"'{value}'")
    return text


def shown(directory, number):
    env = dict(os.environ, BA_LAB_DEVICES=directory, LAB_DEVICE_SHOW="1")
    return subprocess.run(["sh", str(HERE / "lab-device"), str(number)], env=env, capture_output=True,
                          text=True, check=True).stdout.split()


class LabDeviceTest(unittest.TestCase):
    def test_a_numbered_device_has_its_own_name_state_port_and_a_lasting_identity(self):
        with tempfile.TemporaryDirectory() as d:
            state, given, port, assets, seed = shown(d, 17)
            self.assertEqual((state, given, port, assets), (f"{d}/17", "Azure-17", "8782", f"{d}/webapp"))
            self.assertRegex(seed, r"^[0-9A-F]{64}$")
            self.assertEqual(shown(d, 17)[4], seed)
            self.assertNotEqual(shown(d, 18)[4], seed)
            self.assertEqual(oct(os.stat(f"{d}/17/lab-seed").st_mode & 0o777), "0o600")

    def test_a_bad_number_is_refused(self):
        result = subprocess.run(["sh", str(HERE / "lab-device"), "x1"], capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)

    def test_the_setup_script_is_valid_in_both_modes(self):
        for numbers in ("", "1-38"):
            subprocess.run(["bash", "-n"], input=render(numbers), text=True, check=True)

    def test_one_device_per_vm_still_gets_its_own_environment(self):
        text = render("")
        env = re.search(r"cat > /etc/ba-device.env <<ENV\n(.*?)\nENV\n", text, re.S).group(1).splitlines()
        self.assertEqual([line.split("=")[0] for line in env],
                         ["BA_STATE_DIR", "BA_IDENTITY_SEED", "BA_DEVICE_GIVEN_NAME", "BA_DEVICE_NAME",
                          "BA_WEB_PORT", "BA_DEFAULT_SETTINGS", "HOME"])
        self.assertIn("BA_WEB_PORT=80", env)
        self.assertIn("systemctl enable --now ba-device.service", text)

    def test_several_devices_mode_hands_over_to_lab_host_and_does_not_wait(self):
        text = render("1-38")
        self.assertIn('lab-host set "$NUMBERS"', text)
        self.assertIn("systemctl enable --now ba-lab-host.service", text)
        self.assertLess(text.index('if [ -n "$NUMBERS" ]; then\n  # Several'), text.index("python3 - "))


if __name__ == "__main__":
    unittest.main()
