#!/usr/bin/env python3
"""CLI create/join/scoped reads through a temporary loopback Reception. No audio.
Clock reference/cadence are explicit fixtures, not production timing evidence.
"""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time
import signal

ROOT = Path(__file__).resolve().parents[2]
CLI = ROOT / 'scripts/cli/beamaudio'
spec = importlib.util.spec_from_file_location('local_reception', ROOT / 'tests/Reception/local_reception.py')
local_reception = importlib.util.module_from_spec(spec)
spec.loader.exec_module(local_reception)
local_reception.ERL = Path(shutil.which('erl'))
with socket.socket() as sock:
    sock.bind(('127.0.0.1', 0))
    port = sock.getsockname()[1]
with tempfile.TemporaryDirectory(ignore_cleanup_errors=True, prefix='ba-cli-session-') as directory:
    # Normal production algorithm with an explicit system reference and short
    # sampling window for this no-audio fixture. CLI defaults remain unchanged.
    flags = '-ba_device clock_reference system'
    env = dict(os.environ, BA_CLI_HOME=directory, BA_DEFAULT_SETTINGS='', ERL_AFLAGS=flags)
    reception = local_reception.start_reception(port)
    try:
        def run(*args, scalar=False):
            result = subprocess.run([str(CLI), *args], cwd=ROOT, env=env,
                                    capture_output=True, text=True, timeout=40)
            assert result.returncode == 0, (args[:2], result.stderr)
            if args[:1] == ('monitor',):
                assert 'Connecting CLI to the Session' in result.stderr
            return result.stdout.strip() if scalar else json.loads(result.stdout)

        url = f'ws://127.0.0.1:{port}/reception'
        # The test Devices' users allow Inspect in their own settings (Always),
        # read when each Device first starts; audio consent stays off.
        for name in ('test1', 'test2'):
            Path(directory, name).mkdir(parents=True, exist_ok=True)
            Path(directory, name, 'device.config').write_text('{automation,#{choices => #{inspect => always}}}.\n')
        run('new', 'device', '--devicename', 'test1', '--createsession', '--reception', url, '--timeout', '15s')
        session = run('get', 'session', '--devicename', 'test1', scalar=True)
        invitation = run('get', 'invitation', '--devicename', 'test1', scalar=True)
        assert len(session) == 32 and invitation.startswith('beamaudio://')
        def call(device_name, **command):
            return run('call', 'device', '--devicename', device_name, '--request', json.dumps(command))

        # Create the invitation first so the name can only arrive from gossip.
        call('test1', method='rename_session', name='Renamed by admin')
        run('new', 'device', '--devicename', 'test2', '--joinsession', invitation, '--timeout', '15s')
        ready = run('wait', 'device', '--devicename', 'test1,test2', '--until', 'ready', '--timeout', '20s')
        assert ready['state'] == 'ready'
        # Ready covers admission and the clock. Neighbour discovery and
        # delivery of the Session name continue independently.
        deadline = time.monotonic() + 15
        while True:
            views = run('inspect', 'session', '--sessionid', session)['views']
            if len(views) == 2 and all(view['session']['session'] == session
                    and view['session']['name'] == 'Renamed by admin'
                    and len(view['devices']) == 2 for view in views):
                break
            assert time.monotonic() < deadline, 'Both Devices did not discover each other and learn the Session name'
            time.sleep(.25)
        assert all(v['managed']['node'] == 'nonode@nohost' and v['consent'].get('inspect')
                   and not any(on for k, on in v['consent'].items() if k != 'inspect') for v in views), views
        member = run('inspect', 'device', '--devicename', 'test2')
        assert member['session']['name'] == 'Renamed by admin', member['session']
        call('test1', method='grant_privilege', device=member['device'], privilege='on_air')
        end = time.monotonic() + 8
        while 'on_air' not in call('test2', method='snapshot')['session']['privileges']:
            assert time.monotonic() < end, 'on-air grant did not arrive'
            time.sleep(0.25)
        denied = subprocess.run([str(CLI), 'call', 'device', '--devicename', 'test2', '--request',
                                 '{"method":"rename_session","name":"On-air rename"}'],
                                cwd=ROOT, env=env, capture_output=True, text=True, timeout=10)
        assert denied.returncode != 0 and json.loads(denied.stderr)['error'] == 'forbidden', denied.stderr
        scoped = run('inspect', '--devicename', 'test1', '--deviceid', member['device'][:13])
        assert scoped['error'] is None and 'instance' in scoped['result']
        monitor_invitation = invitation  # Forward the same link already used by test2.
        invitation_file = Path(directory, 'monitor-invitation.txt')
        invitation_file.write_text(monitor_invitation + '\n')
        invitation_file.chmod(0o600)
        def monitor():
            return run('monitor', '--once', '--json', '--invitation-file', str(invitation_file), '--timeout', '15s')
        frame = monitor()
        end = time.monotonic() + 15
        while len(frame['devices']) != 3 or not all(row['state'] == 'ok' for row in frame['devices']):
            assert time.monotonic() < end, frame
            frame = monitor()
        observer_name = 'ba-monitor-' + session
        discovered = run('get', 'devices', '--devicename', observer_name)
        assert len(discovered) == 3, discovered
        assert any(' | test1 | ' in row['name'] for row in discovered), discovered
        assert any(' | test2 | ' in row['name'] for row in discovered), discovered
        # `new monitor` starts an independent audio-disabled CLI Device (named CLI).
        run('new', 'monitor', '--joinsession', monitor_invitation, '--wait', 'endpoint')
        run('wait', 'device', '--devicename', 'CLI', '--until', 'admitted', '--timeout', '20s')
        listing = run('list', '--all', '--json')
        assert len(listing) == 4, listing
        assert any(' | test1 | ' in row['name'] for row in listing), listing
        assert any(' | test2 | ' in row['name'] for row in listing), listing
        # --select asks the Session and keeps the Devices whose name matches.
        picked = run('list', '--all', '--json', '--select', '/ test1 /')
        assert len(picked) == 1 and ' | test1 | ' in picked[0]['name'], picked
        table = run('list', '--die-off', '2000', '--t-max', '12000', scalar=True)
        assert 'Renamed by admin' in table and 'Response time:' in table, table
        assert 'Mic' in table and 'Speaker' in table and 'Connected' in table, table
        assert 'BEAM-Audio Monitor running' not in table, table
        run('stop', 'device', '--devicename', 'CLI')
        # A stopped monitor Device comes back the way it was made.
        run('new', 'monitor', '--joinsession', monitor_invitation, '--wait', 'endpoint')
        run('wait', 'device', '--devicename', 'CLI', '--until', 'admitted', '--timeout', '20s')
        observer = run('inspect', 'device', '--devicename', observer_name)
        assert observer['managed']['observer'] and not any(observer['consent'].values())
        # Foreground monitoring can be interrupted without ending membership.
        # A shell's background jobs ignore Ctrl-C; the view must not inherit that.
        signal.signal(signal.SIGINT, signal.default_int_handler)
        view = subprocess.Popen([str(CLI), 'monitor', '--all', '--json', '--interval', '500',
                                 '--invitation-file', str(invitation_file)], env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        assert json.loads(view.stdout.readline())['state'] == 'authorized'
        # Signed Quiescence replies carry public capabilities end to end.
        for _ in range(5):
            named_frame = json.loads(view.stdout.readline())
            # Labels are "<Device type> | <hardware name> | <instance>"; the CLI
            # names the hardware after --devicename, and the observing Device uses the CLI label.
            names = [row.get('name') or '' for row in named_frame['devices']]
            if (any(' | test1 | ' in n for n in names) and any(' | test2 | ' in n for n in names)
                    and any(n.startswith('CLI ') for n in names)):
                break
        else:
            raise AssertionError(('Monitor did not receive Device names',[(r.get('name'),r.get('state')) for r in named_frame['devices']]))
        for row in named_frame['devices']:
            if ' | test1 | ' in (row.get('name') or '') or ' | test2 | ' in (row.get('name') or ''):
                assert row['state'] == 'ok' and 'instance' in row['capabilities'], row
                assert 'audio_diagnostics' not in row['capabilities'], row
        view.send_signal(signal.SIGINT)
        view.wait(timeout=5)
        assert run('inspect', 'device', '--devicename', observer_name)['session']['state'] == 'authorized'
        invitation_file.unlink()
        assert monitor()['state'] == 'authorized', 'active membership required another invitation'
        run('stop', 'device', '--all', '--yes')
        assert not list(Path(directory).glob('*/running.json'))
        print('CLI Session smoke passed: loopback admission, invitation, shared readiness, scoped inspection, teardown; no audio.')
    finally:
        for name in ['CLI', 'test1', 'test2', 'ba-monitor-' + locals().get('session', '')]:
            subprocess.run([str(CLI), 'stop', 'device', '--devicename', name, '--timeout', '2s'],
                           env=env, capture_output=True, timeout=25)
        reception.terminate()
        reception.wait(timeout=10)
