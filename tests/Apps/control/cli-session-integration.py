#!/usr/bin/env python3
"""CLI create/join/scoped reads through a temporary loopback Reception. No audio.
Clock reference/cadence are explicit fixtures, not production timing evidence.
"""
import json
from pathlib import Path
import signal
import subprocess
import time

from cli_session import CLI, cli_session


def main():
    with cli_session("session") as cli:
        def run(*args, scalar=False):
            result = cli.attempt(*args)
            assert result.returncode == 0, (args[:2], result.stderr)
            if args[:1] == ('monitor',):
                assert 'Connecting CLI to the Session' in result.stderr
            return result.stdout.strip() if scalar else json.loads(result.stdout)

        # The test Devices' users allow Inspect in their own settings (Always),
        # read when each Device first starts; audio consent stays off.
        for name in ('test1', 'test2'):
            Path(cli.devices, name).mkdir(parents=True, exist_ok=True)
            Path(cli.devices, name, 'user.device.config').write_text('{automation,#{choices => #{inspect => always}}}.\n')
        cli.create('test1')
        session = run('get', 'session', '--devicename', 'test1', scalar=True)
        invitation = cli.invitation
        assert len(session) == 32 and invitation.startswith('beamaudio://')
        # Create the invitation first so the name can only arrive from gossip.
        cli.call('test1', 'rename_session', name='Renamed by admin')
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
        # Speakers and microphones of every Device, in one form. Nothing is opened.
        for verb in ('speaker', 'microphone'):
            rows = run(verb, '--devicename', 'test1', '--json')
            assert not [r for r in rows if r.get('error')], rows
            assert all({'label', 'volume_pct', 'level_db', 'applied_offset_ms', 'location'} <= set(r) for r in rows), rows
        assert 'No answer' not in run('speaker', scalar=True)
        clocks = run('measure', 'clock_sync', '--devicename', 'test1', '--json')
        assert len(clocks) >= 2 and all(r['clock']['state'] == 'synchronized' for r in clocks), clocks
        assert cli.attempt('apply', '--devicename', 'test1').returncode, 'applied without a round'
        cli.grant('test1', 'test2')
        assert cli.api('test2', 'rename_session', name='On-air rename')['error'] == 'forbidden'
        scoped = run('inspect', '--devicename', 'test1', '--deviceid', member['device'][:13])
        assert scoped['error'] is None and 'instance' in scoped['result']
        monitor_invitation = invitation  # Forward the same link already used by test2.
        invitation_file = cli.home / 'monitor-invitation.txt'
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
        # Admitted comes before the first neighbour, through which the others answer.
        listing = cli.wait('CLI did not list all four Devices', 15,
                           lambda: run('list', '--all', '--json'), lambda rows: len(rows) == 4)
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
        # A shell's background jobs ignore Ctrl-C; the view must not inherit that.
        signal.signal(signal.SIGINT, signal.default_int_handler)
        view = subprocess.Popen([str(CLI), 'monitor', '--all', '--json', '--interval', '500',
                                 '--invitation-file', str(invitation_file)], env=cli.env,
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
        assert run('inspect', 'device', '--devicename', observer_name)['session']['state'] == 'authorized'
        invitation_file.unlink()
        assert monitor()['state'] == 'authorized', 'active membership required another invitation'
        # The monitored Device stops when its live view ends.
        view.send_signal(signal.SIGINT)
        view.wait(timeout=5)
        cli.wait('The monitored Device did not stop', 15,
                 lambda: cli.attempt('inspect', 'device', '--devicename', observer_name).returncode, lambda code: code != 0)
        # Leave one Session by its ID or link, or all of them.
        def sessions(name):
            return [tab['session'] for tab in cli.api(name, 'list_sessions')['sessions'] if tab['session']]
        def left(name, *remaining):
            cli.wait(f'{name} did not leave', 15, lambda: sessions(name), lambda now: now == list(remaining))
        slot = cli.api('test1', 'new_session')['session_id']
        reply = cli.api('test1', 'create_session', session=slot, name='Second', receptions=[cli.url])
        assert reply['error'] is None, reply['error']
        second = next(s for s in cli.wait('No second Session', 15, lambda: sessions('test1'), lambda now: len(now) == 2)
                      if s != session)
        assert cli.attempt('leave', '0' * 32, 'test1').returncode == 1
        run('leave', second.lower(), '--device', 'test1')
        left('test1', session)
        run('leave', invitation, 'test2')
        left('test2')
        cli.api('test1', 'create_session', session=cli.api('test1', 'new_session')['session_id'],
                name='Third', receptions=[cli.url])
        cli.wait('No third Session', 15, lambda: sessions('test1'), lambda now: len(now) == 2)
        assert len(run('leave', 'all', 'test1')) == 2
        left('test1')
        run('stop', 'device', '--all', '--yes')
        assert not list(cli.devices.glob('*/running.json'))
        print('CLI Session smoke passed: loopback admission, invitation, shared readiness, scoped inspection, teardown; no audio.')


if __name__ == "__main__":
    main()
