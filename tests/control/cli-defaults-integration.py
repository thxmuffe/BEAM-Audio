#!/usr/bin/env python3
"""A CLI Device starts from the repository's master device.config.

Copies the master to builds/CLI as the CLI build does, starts a real CLI Device
with no saved state, and checks it took the master's defaults: its saved Session
and its automation switches. A typo in the master makes the Device ignore it, and
this test fails. Idle only, no audio."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
ROOT = Path(__file__).resolve().parents[2]
CLI = ROOT / 'scripts/cli/beamaudio'
MASTER = ROOT / 'src/device/configuration/device.config'
# What the CLI build does (src/cli/build.sh).
build = ROOT / 'builds/CLI'
build.mkdir(parents=True, exist_ok=True)
shutil.copyfile(MASTER, build / 'device.config')
master = MASTER.read_text()
session = re.search(r'sessions\s*=>\s*#\{<<"([0-9A-F]+)">>', master).group(1)
with tempfile.TemporaryDirectory(ignore_cleanup_errors=True, prefix='ba-cli-defaults-') as directory:
    env = {k: v for k, v in os.environ.items() if k != 'BA_DEFAULT_SETTINGS'}
    env['BA_CLI_HOME'] = directory
    def run(*args):
        result = subprocess.run([str(CLI), *args, '--devicename', 'defaults', '--timeout', '15s'],
                                env=env, capture_output=True, text=True, timeout=40)
        assert result.returncode == 0, (args, result.stderr)
        return json.loads(result.stdout)
    try:
        run('new', 'device')
        snapshot = run('call', 'device', '--request', '{"method":"snapshot"}')
        assert session in snapshot['contacts']['sessions'], \
            'the Device did not take the master device.config (is it valid Erlang terms?)'
        assert 'beamaudio://' in snapshot['contacts']['sessions'][session]['link']
        assert snapshot['configuration']['auto_accept'] is True, 'automation from the master not applied'
        print('CLI defaults passed: a new CLI Device took the saved Session and automation from the master device.config.')
    finally:
        subprocess.run([str(CLI), 'stop', 'device', '--devicename', 'defaults', '--timeout', '2s'],
                       env=env, capture_output=True, timeout=25)
