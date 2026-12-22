#!/usr/bin/env python3
"""Session memory through the public CLI only: two real Devices, local Reception.
Uses disposable keys/state; no UI, capture or playback hardware.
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

ROOT = Path(__file__).resolve().parents[2]
CLI = ROOT / 'scripts/cli/beamaudio'
spec = importlib.util.spec_from_file_location('local_reception', ROOT / 'tests/Reception/local_reception.py')
local_reception = importlib.util.module_from_spec(spec)
spec.loader.exec_module(local_reception)
local_reception.ERL = Path(shutil.which('erl'))

with socket.socket() as sock:
    sock.bind(('127.0.0.1', 0))
    port = sock.getsockname()[1]

with tempfile.TemporaryDirectory(ignore_cleanup_errors=True, prefix='ba-cli-session-memory-') as directory:
    env = dict(os.environ, BA_CLI_HOME=directory, BA_DEFAULT_SETTINGS='')
    reception = local_reception.start_reception(port)

    def run(*args, scalar=False, ok=True):
        result = subprocess.run([str(CLI), *args, '--timeout', '10s'], cwd=ROOT,
                                env=env, capture_output=True, text=True, timeout=30)
        if not ok:
            assert result.returncode != 0, args[:2]
            return
        assert result.returncode == 0, (args[:2], result.stderr)
        return result.stdout.strip() if scalar else json.loads(result.stdout)

    def inspect(name):
        return run('inspect', 'device', '--devicename', name)

    def joined(name, session_id, peer):
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            state = inspect(name)
            if (state['session'].get('session') == session_id and
                    any(d['id'] == peer and d['state'] == 'authorized' for d in state['devices'])):
                return state
            time.sleep(.1)
        raise AssertionError(f'{name} did not reconnect to its peer')

    try:
        url = f'ws://127.0.0.1:{port}/reception'
        run('new', 'device', '--devicename', 'creator', '--createsession', '--reception', url)
        creator = inspect('creator')
        assert creator['session']['activity'] == 'empty', creator['session']
        session_id = creator['session']['session']
        invitation = run('get', 'invitation', '--devicename', 'creator', scalar=True)
        run('new', 'device', '--devicename', 'member', '--joinsession', invitation)
        member = joined('member', session_id, creator['device'])
        assert not any(member['consent'].values())
        identity = member['device']
        frame = run('monitor', '--all', '--devicename', 'member', '--once', '--json', '--metrics')
        assert frame['clock']['offset_policy']['offset_ms'] == 1500
        plain = run('monitor', '--all', '--devicename', 'member', '--once', scalar=True)
        assert 'Response time: 1500 ms' in plain
        local = next(row for row in frame['devices'] if row['id'] == identity)
        assert local['local'] and local['state'] == 'ok' and 'audio_diagnostics' in local['capabilities']
        assert all(not row['consent'] for row in local['capabilities']['audio'].values())
        creator_row = next(row for row in frame['devices'] if row['id'] == creator['device'])
        assert set(creator_row['privileges']) == {'grant', 'on_air', 'ban'}, creator_row
        assert '+♪⊘' in plain, plain
        print('PASS: CLI shows Session response time and diagnostic JSON without enabling audio or creating an observer', flush=True)
        def call_member(**command):
            return run('call', 'device', '--devicename', 'member', '--request', json.dumps(command))

        slot = call_member(method='new_session')['session_id']
        extra = call_member(method='create_session', session=slot, name='Second monitor Session', receptions=[url])
        extra_id = extra['session']['session']
        plain = run('monitor', '--all', '--devicename', 'member', '--once', '--details', scalar=True)
        snapshot = Path(directory, 'member', 'monitor-snapshot.json')
        assert plain.startswith('BEAM-Audio Monitor running\nmore info: ' + str(snapshot)), plain
        assert 'Second monitor Session' in plain and plain.count('Response time:') == 2, plain
        local_id = 'ID: ' + identity[:12]
        assert plain.count(local_id) == 2 and plain.index('----') < plain.index(local_id), plain
        if os.name != 'nt':
            assert snapshot.stat().st_mode & 0o077 == 0
        data = json.loads(snapshot.read_text())
        assert {f['session']['session'] for f in data['sessions']} == {session_id, extra_id}, data
        assert all(f['device'] == identity for f in data['sessions']), data
        assert {f['session']['session']: f['session']['activity'] for f in data['sessions']} == {
            session_id: 'quiet', extra_id: 'empty'}, data
        call_member(method='close_session', session=extra['session_id'])
        invitation_file = Path(directory) / 'invitation.txt'
        invitation_file.write_text(invitation + '\n')
        invitation_file.chmod(0o600)
        run('monitor', '--all', '--once', '--json', '--metrics', '--invitation-file', str(invitation_file))
        observer = inspect('ba-monitor-' + session_id)
        assert observer['managed']['observer'] and observer['device_name'].startswith('CLI ')
        assert not any(observer['consent'].values())
        print('PASS: an independent CLI observer identifies itself as a CLI Device with audio OFF', flush=True)

        memory = Path(directory) / 'monitor.json'
        if os.name != 'nt':
            assert memory.stat().st_mode & 0o077 == 0
        saved = memory.read_bytes(), memory.stat().st_mtime_ns
        run('monitor', '--all', '--once', '--json', '--no-user-state', ok=False)
        run('monitor', '--all', '--once', '--json', '--no-user-state', '--invitation-file', str(invitation_file))
        assert (memory.read_bytes(), memory.stat().st_mtime_ns) == saved
        run('stop', 'device', '--devicename', 'ba-monitor-' + session_id)
        invitation_file.unlink()
        restored = run('monitor', '--all', '--once', '--json')
        assert restored['session']['session'] == session_id
        again = inspect('ba-monitor-' + session_id)
        assert again['device'] == observer['device'] and not any(again['consent'].values())
        print('PASS: monitor remembers and rejoins its last Session; --no-user-state skips selection memory without overwriting it', flush=True)

        run('stop', 'device', '--devicename', 'member')
        run('new', 'device', '--devicename', 'member')
        assert joined('member', session_id, creator['device'])['device'] == identity
        print('PASS: public CLI restart retains Device identity and returns to its Session', flush=True)

        # Off stays off, also for a Device that may give rights; the name is kept.
        for name in ('member', 'creator'):
            named = inspect(name)['session']['name']
            run('call', 'device', '--devicename', name, '--request', '{"method":"leave_session"}')
            run('stop', 'device', '--devicename', name)
            run('new', 'device', '--devicename', name)
            time.sleep(1)
            off = inspect(name)
            assert off['session']['state'] == 'idle', off['session']
            assert off['contacts']['sessions'][session_id]['name'] == named, off['contacts']
            run('call', 'device', '--devicename', name, '--request',
                json.dumps({'method': 'join_session', 'invitation': invitation}))
        joined('member', session_id, creator['device'])
        print('PASS: a Session that was left stays off after a restart and keeps its name', flush=True)

        run('forget', 'session', '--devicename', 'member', '--sessionid', 'invalid', ok=False)
        forgotten = run('forget', 'session', '--devicename', 'member', '--sessionid', session_id)
        assert forgotten['session']['state'] == 'idle'
        assert session_id not in forgotten['contacts']['sessions']
        other = inspect('creator')
        assert other['session']['session'] == session_id and 'grant' in other['session']['privileges']
        assert other['device'] == creator['device']

        run('stop', 'device', '--devicename', 'member')
        run('new', 'device', '--devicename', 'member')
        restarted = inspect('member')
        assert restarted['device'] == identity and restarted['session']['state'] == 'idle'
        assert session_id not in restarted['contacts']['sessions']
        print('PASS: CLI Forget stays forgotten after restart; another Device keeps its Session', flush=True)

        run('stop', 'device', '--devicename', 'member')
        run('new', 'device', '--devicename', 'member', '--joinsession', invitation)
        returned = joined('member', session_id, creator['device'])
        assert returned['device'] == identity and session_id in returned['contacts']['sessions']
        print('PASS: explicit CLI Join remembers the same Session without changing Device identity', flush=True)
    finally:
        subprocess.run([str(CLI), 'stop', 'device', '--all', '--yes', '--timeout', '5s'],
                       env=env, capture_output=True, timeout=30)
        reception.terminate()
        reception.wait(timeout=10)
