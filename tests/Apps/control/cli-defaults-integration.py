#!/usr/bin/env python3
"""A CLI Device starts from the repository's master system.device.config.

Generates the settings as the builds do, with a made-up saved Session as the local
settings, starts a real CLI Device with no saved state, and checks it took both. A
typo in the master makes the Device ignore it, and this test fails. Idle only, no
audio; it does not touch builds/Apps/CLI or your own device.local.config."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
ROOT = Path(__file__).resolve().parents[3]
CLI = ROOT / 'scripts/cli/beamaudio'
SESSION = '0123456789ABCDEF0123456789ABCDEF'  # made up; not opened, so nothing is joined
with tempfile.TemporaryDirectory(ignore_cleanup_errors=True, prefix='ba-cli-defaults-') as directory:
    env = {k: v for k, v in os.environ.items() if k != 'BA_DEFAULT_SETTINGS'}
    env['BA_CLI_HOME'] = directory
    # What the builds do, with other local settings than the person's own.
    local, settings = Path(directory, 'local.config'), Path(directory, 'defaults.config')
    local.write_text('{saved_sessions,#{sessions => #{<<"%s">> => '
                     '#{link => <<"beamaudio://s/test">>,last => 0}},forgotten_sessions => #{}}}.\n' % SESSION)
    subprocess.run(['bash', str(ROOT / 'scripts/device-settings.sh'), str(settings), str(local)], check=True)
    env['BA_DEFAULT_SETTINGS'] = str(settings)
    def run(*args):
        result = subprocess.run([str(CLI), *args, '--devicename', 'defaults', '--timeout', '15s'],
                                env=env, capture_output=True, text=True, timeout=40)
        assert result.returncode == 0, (args, result.stderr)
        return json.loads(result.stdout)
    try:
        run('new', 'device')
        snapshot = run('call', 'device', '--request', '{"method":"snapshot"}')
        assert SESSION in snapshot['contacts']['sessions'], \
            'the Device did not take the generated settings (is system.device.config valid Erlang terms?)'
        assert 'beamaudio://' in snapshot['contacts']['sessions'][SESSION]['link']
        assert snapshot['configuration']['auto_accept'] is True, 'automation from the master not applied'
        print('CLI defaults passed: a new CLI Device took automation from the master system.device.config and the saved Session from local settings.')
    finally:
        subprocess.run([str(CLI), 'stop', 'device', '--devicename', 'defaults', '--timeout', '2s'],
                       env=env, capture_output=True, timeout=25)
