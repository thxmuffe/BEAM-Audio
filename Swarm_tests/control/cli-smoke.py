#!/usr/bin/env python3
"""Real independent CLI VMs and local sockets; no Session/network/audio hardware."""
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
# The same escript on every platform; Windows starts it through the .cmd launcher.
CLI = ROOT / ('scripts/cli/beamaudio.cmd' if os.name == 'nt' else 'scripts/cli/beamaudio')

with tempfile.TemporaryDirectory(ignore_cleanup_errors=True, prefix='ba-cli-check-') as directory:
    env = dict(os.environ, BA_CLI_HOME=directory, BA_DEFAULT_SETTINGS='')

    def run(*args, ok=True):
        result = subprocess.run([str(CLI), *args], cwd=ROOT, env=env,
                                capture_output=True, text=True, timeout=35)
        if ok:
            assert result.returncode == 0, (args, result.stderr)
            return json.loads(result.stdout)
        assert result.returncode != 0, args
        return result

    try:
        help_result = subprocess.run([str(CLI), '--help'], env=env, capture_output=True, text=True, timeout=10)
        assert help_result.returncode == 0 and 'inspect' in help_result.stdout
        assert not list(Path(directory).iterdir()), 'help created state'
        run('new', 'device', '--devicename', '../invalid', ok=False)
        run('new', 'device', '--devicename', 'bad', '--enable', 'publish', ok=False)
        run('new', 'device', '--devicename', 'badtimeout', '--timeout', '0ms', ok=False)
        assert not Path(directory, 'badtimeout').exists(), 'invalid timeout launched a Device'
        for name in ['test1', 'test2']:
            response = run('new', 'device', '--devicename', name, '--timeout', '10s')
            assert response['condition'] == 'endpoint'
        one = run('inspect', 'device', '--devicename', 'test1')
        two = run('inspect', 'device', '--devicename', 'test2')
        for name, view in [('test1', one), ('test2', two)]:
            assert view['profile'] == 'session_control'
            assert view['managed']['node'] == 'nonode@nohost'
            assert view['managed']['name'] == name
            assert view['session']['state'] == 'idle'
            assert not any(view['consent'].values())
            record_path = Path(directory, name, 'running.json')
            record = json.loads(record_path.read_text())
            if os.name == 'nt':
                # Windows: loopback port from the private record; the profile ACL
                # protects the files, and every request needs the instance secret.
                connection = socket.create_connection(('127.0.0.1', record['port']), timeout=5)
            else:
                assert record_path.stat().st_mode & 0o077 == 0
                assert Path(directory, name, 'identity.seed').stat().st_mode & 0o077 == 0
                assert Path(record['socket']).stat().st_mode & 0o777 == 0o600
                connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                connection.connect(record['socket'])
            with connection:
                connection.sendall(b'{"instance":"wrong","method":"stop"}\n')
                assert json.loads(connection.recv(4096))['error'] == 'Device instance mismatch.'
        assert one['device'] != two['device']
        assert one['managed']['os_pid'] != two['managed']['os_pid']
        assert one['managed']['instance'] != two['managed']['instance']
        run('new', 'device', '--devicename', 'test1', ok=False)
        assert run('inspect', 'device', '--devicename', 'test1')['managed']['instance'] == one['managed']['instance']
        run('wait', 'device', '--devicename', 'test1,test2', '--until', 'endpoint', '--timeout', '1s')
        failure = run('wait', 'device', '--devicename', 'test1,test2', '--until', 'ready', '--timeout', '100ms', ok=False)
        assert json.loads(failure.stderr)['error'] == 'readiness_timeout'
        # Stopping more than one Device needs --yes; nothing stops without it.
        refused = run('stop', 'device', '--all', ok=False)
        assert json.loads(refused.stderr)['error'] == 'confirmation_required', refused.stderr
        assert run('inspect', 'device', '--devicename', 'test2')['device'] == two['device']
        # --select picks Devices by a regular expression on their names.
        assert run('inspect', 'device', '--select', '/^test2$/')['device'] == two['device']
        both = run('stop', 'device', '--select', '^test', ok=False)
        assert json.loads(both.stderr)['error'] == 'confirmation_required', both.stderr
        none = run('inspect', 'device', '--select', '^nothing', ok=False)
        assert json.loads(none.stderr)['error'] == 'no_matching_device', none.stderr
        run('inspect', 'device', '--select', '^test', '--devicename', 'test1', ok=False)
        run('get', 'session', '--devicename', 'test1', ok=False)
        run('get', 'invitation', '--devicename', 'test1', ok=False)
        run('stop', 'device', '--devicename', 'test1')
        assert run('inspect', 'device', '--devicename', 'test2')['device'] == two['device']
        # Explicit new, not saved start/restore: only identity persists in step 1/2.
        run('new', 'device', '--devicename', 'test1', '--timeout', '10s')
        again = run('inspect', 'device', '--devicename', 'test1')
        assert again['device'] == one['device']
        assert again['managed']['instance'] != one['managed']['instance']
        assert again['session']['state'] == 'idle' and not any(again['consent'].values())
        run('kill', 'device', '--devicename', 'test1')
        run('stop', 'device', '--all', '--yes')
        assert not list(Path(directory).glob('*/running.json'))
        assert not list(Path(directory).glob('*/launch.json'))
        print('CLI smoke passed: independent VMs, protected local API, identity isolation, readiness, stop/kill; no audio/Session.')
    finally:
        # Every Device this check may have started, including ones a failed step launched.
        subprocess.run([str(CLI), 'kill', 'device', '--all', '--yes'], env=env, capture_output=True, timeout=25)
