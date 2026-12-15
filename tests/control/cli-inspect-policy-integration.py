#!/usr/bin/env python3
"""The target Device alone decides whether `beamaudio inspect` may read it.

Two real CLI Devices share a Session. The target's Inspect choice goes
Don't -> Always -> Don't; the asking Device's `inspect logs` must be refused,
then work, then be refused again. Auto accept stays off (no master config).
"""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
CLI = ROOT / 'scripts/cli/beamaudio'
spec = importlib.util.spec_from_file_location('local_reception', ROOT / 'tests/Reception/local_reception.py')
local_reception = importlib.util.module_from_spec(spec)
spec.loader.exec_module(local_reception)
local_reception.ERL = Path(shutil.which('erl'))
with socket.socket() as sock:
    sock.bind(('127.0.0.1', 0))
    port = sock.getsockname()[1]
with tempfile.TemporaryDirectory(ignore_cleanup_errors=True, prefix='ba-inspect-policy-') as directory:
    env = dict(os.environ, BA_CLI_HOME=directory, BA_DEFAULT_SETTINGS='', ERL_AFLAGS='-ba_device clock_reference system')
    reception = local_reception.start_reception(port)
    try:
        def cli(*args, timeout=40):
            return subprocess.run([str(CLI), *args], cwd=ROOT, env=env, capture_output=True, text=True, timeout=timeout)

        def run(*args):
            done = cli(*args)
            assert done.returncode == 0, (args[:2], done.stderr)
            return done.stdout.strip()

        def call(name, **command):
            reply = json.loads(run('call', 'device', '--devicename', name, '--request', json.dumps(command)))
            return reply.get('result', reply) if isinstance(reply, dict) else reply

        url = f'ws://127.0.0.1:{port}/reception'
        run('new', 'device', '--devicename', 'target', '--createsession', '--reception', url, '--timeout', '15s')
        invitation = run('get', 'invitation', '--devicename', 'target')
        run('new', 'device', '--devicename', 'asker', '--joinsession', invitation, '--timeout', '15s')
        run('wait', 'device', '--devicename', 'target,asker', '--until', 'ready', '--timeout', '20s')
        target_id = call('target', method='snapshot')['device']
        assert call('target', method='snapshot')['configuration']['auto_accept'] is False

        log = Path(directory, 'target.log')

        def read_log():
            log.unlink(missing_ok=True)
            return cli('inspect', 'logs', '--devicename', 'asker', '--deviceid', target_id, '--output', str(log), timeout=60)

        def choose(value):
            call('target', method='policy', key='inspect', value=value)

        choose('no')
        refused = read_log()
        assert refused.returncode != 0 and not log.exists(), ('Don\'t must refuse', refused.stdout, refused.stderr)

        choose('always')
        allowed = read_log()
        assert allowed.returncode == 0 and log.stat().st_size > 0, ('Always must allow', allowed.stdout, allowed.stderr)

        choose('no')
        refused_again = read_log()
        assert refused_again.returncode != 0 and not log.exists(), (
            'Don\'t must refuse again', refused_again.stdout, refused_again.stderr)
        print('PASS: Inspect Don\'t refused the log, Always allowed it, Don\'t refused it again.')
    finally:
        subprocess.run([str(CLI), 'kill', 'device', '--all', '--yes'], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
