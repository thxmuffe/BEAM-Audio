"""App-style OTP startup restores a Device into its saved Session."""
import importlib.util
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time

HERE = Path(__file__).resolve().parent

def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

control = load('control', HERE / 'session-gossip-integration.py')
local_reception = load('local_reception', HERE.parent / 'Reception/local_reception.py')
local_reception.ERL = Path(shutil.which('erl'))

with socket.socket() as sock:
    sock.bind(('127.0.0.1', 0))
    port = sock.getsockname()[1]
paths = list((control.ROOT / 'builds/intermediates/control/default/lib').glob('*/ebin'))
output = control.ROOT / 'builds/intermediates/session-reconnect-check'
output.mkdir(parents=True, exist_ok=True)
subprocess.run([shutil.which('erlc'), '-Werror', '-o', str(output),
                str(HERE / 'ba_session_probe.erl')], check=True)
paths = [output, *paths]
runtimes = []
reception = local_reception.start_reception(port)
try:
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as state:
        def runtime(name, seed=None, platform=None):
            r = control.Runtime(paths, seed=seed, state=str(Path(state) / name),
                                extra_env={'BA_PLATFORM': platform} if platform else {})
            runtimes.append(r)
            return r

        def app(d, ready=lambda s: True, timeout=20):
            # The Device API snapshot, as the app reads it: it follows the Session tab the
            # saved link restored, which can take a moment after the Device starts.
            deadline = time.monotonic() + timeout
            while True:
                snapshot = d.request('api', request={'method': 'snapshot'})
                if ready(snapshot) or time.monotonic() > deadline:
                    return snapshot
                time.sleep(.1)

        url = f'ws://127.0.0.1:{port}/reception'
        owner = runtime('owner')
        assert owner.request('create', receptions=[url])['ok']
        invitation = owner.request('invite')['value']
        member = runtime('member')
        assert member.request('join', invitation=invitation, reception=url)['ok']
        # v6 links carry no name; it arrives in the creator's signed policy.
        old = control.wait(member, lambda s: s['membership']['state'] == 'authorized'
                           and s['membership']['name'] == 'Test gathering')['membership']
        # A saved Passport replaces the admission link: no invitation required at restart.
        # Saved asynchronously after authorization, in the tab's own folder.
        deadline = time.monotonic() + 20
        found = lambda: next((Path(state) / 'member').rglob('session_connection.term'), None)
        while not found() and time.monotonic() < deadline:
            time.sleep(.1)
        saved_path = found()
        assert saved_path
        # Windows has no POSIX permission bits; Python reports 0o666 there.
        if os.name != 'nt':
            assert saved_path.stat().st_mode & 0o777 == 0o600
        seed = member.seed
        assert member.request('disconnect_app')['ok']
        assert member.request('session_status') == {'state': 'idle'}
        member.close()
        member = runtime('member', seed)
        first = app(member, lambda s: s.get('connection', {}).get('name'))
        assert 'connection' in first, first
        assert first['connection']['name'] == 'Test gathering', first['connection']
        assert first['connection']['state'] in ('rejoining', 'joined')
        restored = control.wait(member, lambda s: s['membership']['state'] == 'authorized')['membership']
        assert restored['session'] == old['session']
        assert restored['privileges'] == old['privileges']
        assert app(member, lambda s: s.get('connection', {}).get('state') == 'joined')['connection']['state'] == 'joined'
        # Forget is local: a Device forgotten while its app is closed returns
        # through its saved invitation on restart.
        assert member.request('disconnect_app')['ok']
        member.close()
        assert owner.request('forget', peer=member.identity['id'])['ok']
        member = runtime('member', seed)
        app(member, lambda s: s.get('connection', {}).get('name'))
        control.wait(member, lambda s: s['membership']['state'] == 'authorized')
        # An explicit Leave differs from closing the app: it clears reconnect intent.
        assert member.request('leave_session')['ok']
        member.close()
        member = runtime('member', seed)
        fresh = app(member)
        assert fresh['session'] == {'state': 'idle'} and fresh['connection'] == {'state': 'idle'}
        # A grant holder's restart returns to the same Session through its link.
        owner_seed = owner.seed
        owner.close()
        for platform in ('mac', 'ios'):
            owner = runtime('owner', owner_seed, platform=platform)
            # Plain application startup, before any bridge/UI configure call.
            restarted = app(owner, lambda s: s.get('connection', {}).get('name'))['connection']
            assert restarted['state'] in ('joined', 'rejoining'), restarted
            assert restarted['name'] == 'Test gathering' and restarted['session'] == old['session']
            owner.close()
        print('PASS: OTP immediately restores participant from its saved link and policy; same Session; private storage; a removed Device returns by its link; explicit Leave clears intent; grant holder restart returns to the same Session; no UI or audio')
finally:
    for r in runtimes:
        r.close()
    reception.terminate()
    try:
        reception.wait(timeout=5)
    except subprocess.TimeoutExpired:
        reception.kill()
        reception.wait()
