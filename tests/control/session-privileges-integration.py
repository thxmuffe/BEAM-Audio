"""Three real local Devices: requested privileges, shared grant, return and Ban."""
import importlib.util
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

def main():
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    output = control.ROOT / 'builds/intermediates/session-control-check'
    output.mkdir(parents=True, exist_ok=True)
    subprocess.run([shutil.which('erlc'), '-Werror', '-o', str(output), str(HERE / 'ba_session_probe.erl')], check=True)
    paths = [output, *(control.ROOT / 'builds/intermediates/control/default/lib').glob('*/ebin')]
    devices = []
    reception = local_reception.start_reception(port)
    try:
        with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as state:
            def device(name, seed=None):
                d = control.Runtime(paths, seed=seed, state=str(Path(state) / name))
                devices.append(d)
                return d
            NAMED = {'grant', 'on_air', 'ban'}
            def holds(d, *wanted):
                return control.wait(d, lambda s: s['membership']['state'] == 'authorized'
                                    and NAMED & set(s['membership']['privileges']) == set(wanted))
            def knows_grant(d, holder):
                # Privileges are promises every Device hears (PLAN 4d).
                return control.wait(d, lambda s: holder.identity['id'] in s['membership']['grant_holders'])
            def clocks(*ds):
                started=time.monotonic();deadline=started+10;trace=[]
                def view(d):
                    c=d.request('clock_snapshot');return (c['state'],c['role'],str(c.get('master'))[:6],c.get('filter_reset_reason'),c.get('filter_sample_count'))
                while not all(d.request('clock_snapshot')['state']=='synchronized' for d in ds):
                    v=[view(d) for d in ds]
                    if not trace or trace[-1][1]!=v:trace.append((round(time.monotonic()-started,1),v))
                    # On failure: final clocks, membership views and the state timeline.
                    assert time.monotonic()<deadline, ([(d.identity["id"][:8],d.request("clock_snapshot"),
                        {k:d.request('snapshot')['membership'].get(k) for k in ('privileges','participants','state')}) for d in ds],trace)
                    time.sleep(.05)
            def told(d, subject, text, level='info'):
                # Info and debug entries are derived locally by every Device, never sent.
                deadline=time.monotonic()+10
                while not any(m.get('level')==level and m['sender']==subject.identity['id'] and m['text']==text for m in d.request('chat_history')):
                    assert time.monotonic()<deadline, (text, d.request('chat_history'))
                    time.sleep(.05)
            url = f'ws://127.0.0.1:{port}/reception'
            a = device('creator')
            assert a.request('create', receptions=[url])['ok']
            control.wait(a, lambda s: s['reception']['connections'][url]['connected'])
            holds(a, 'grant', 'on_air', 'ban')
            invitation = a.request('invite')['value']
            b, c = device('second'), device('third')
            for d in (b, c):
                assert d.request('join', invitation=invitation, reception=url)['ok']
                holds(d)
                # Requests go to grant holders this Device is paired with now.
                control.wait(d, lambda s: a.identity['id'] in s['membership']['participants'])
            # Every privilege is requested; a grant holder answers.
            assert b.request('request_privilege',privilege='on_air')['ok']
            control.wait(a,lambda s: s['membership']['requests'].get(b.identity['id']) == ['on_air'])
            # Both the asking Device and the one that can answer see the request in chat.
            # Requests and on-air grants are debug entries (shown with debug messages on).
            told(a, b, 'asks to go on air', 'debug'); told(b, b, 'asks to go on air', 'debug')
            assert a.request('decline_privilege',peer=b.identity['id'],privilege='on_air')['ok']
            # The answer is gossip, recorded by the Session in its own time.
            control.wait(a,lambda s: b.identity['id'] not in s['membership']['requests'])
            assert c.request('decline_privilege',peer=b.identity['id'],privilege='on_air') == {'error': 'grant_required'}
            assert b.request('request_privilege',privilege='on_air')['ok']
            control.wait(a,lambda s: s['membership']['requests'].get(b.identity['id']) == ['on_air'])
            assert a.request('grant_privilege',peer=b.identity['id'],privilege='on_air')['ok']
            holds(b,'on_air')
            for d in (a, b): told(d, b, 'can now go on air', 'debug')
            assert a.request('take_privilege',peer=b.identity['id'],privilege='on_air')['ok']
            holds(b)
            # Losing a privilege is debug-level: never an info entry.
            for d in (a, b, c): assert not any(m['text']=='can no longer go on air' and m.get('level')!='debug' for m in d.request('chat_history'))
            # The answer is gossip, recorded by the Session in its own time.
            control.wait(a,lambda s: b.identity['id'] not in s['membership']['requests'])
            # The grant holder's own policy answers on-air requests: no, then always.
            assert a.request('answer_on_air_requests',value='no')['ok']
            assert c.request('request_privilege',privilege='on_air')['ok']
            assert a.request('answer_on_air_requests',value='always')['ok']
            assert c.identity['id'] not in a.request('snapshot')['membership']['requests']
            assert c.request('request_privilege',privilege='on_air')['ok']
            holds(c,'on_air')
            assert a.request('take_privilege',peer=c.identity['id'],privilege='on_air')['ok']
            holds(c)
            assert a.request('answer_on_air_requests',value='ask')['ok']
            assert b.request('request_privilege',privilege='on_air')['ok']
            assert a.request('grant',peer=b.identity['id'],permissions=['on_air'])['ok']
            holds(b, 'on_air')
            assert b.request('ban',peer=c.identity['id'],banned=True)=={'error':'ban_privilege_required'}
            assert b.request('grant_privilege', peer=c.identity['id'], privilege='on_air') == {'error': 'grant_required'}
            assert a.request('grant_privilege', peer=b.identity['id'], privilege='grant')['ok']
            holds(b, 'grant', 'on_air')
            knows_grant(c, b)
            clocks(a, b, c)
            # A join is a new signed member, shown once; link presence is debug-only.
            told(a, b, 'joined the Session'); told(a, c, 'joined the Session')
            assert sum(m['text']=='joined the Session' and m['sender']==b.identity['id'] for m in a.request('chat_history'))==1
            assert not any(m['text'] in ('is here','is online') and m.get('level')!='debug' for d in (a, b, c) for m in d.request('chat_history'))
            timeline=b.request('clock_snapshot')['timeline']
            first_id, first_seed = a.identity['id'], a.seed
            assert a.request('leave_session')['ok']
            assert b.request('grant_privilege', peer=c.identity['id'], privilege='on_air')['ok']
            holds(c, 'on_air')
            clocks(b, c)
            assert b.request('clock_snapshot')['timeline']==timeline
            assert c.request('clock_snapshot')['timeline']==timeline
            # Giving up grant does not stop an on-air Device or its clock service.
            assert b.request('take_privilege',peer=b.identity['id'],privilege='grant')['ok']
            holds(b,'on_air')
            clocks(b, c)
            assert b.request('clock_snapshot')['timeline']==timeline
            # Reachability is Reception's report (refreshed every 2 s), not live pairing.
            control.wait(b, lambda s: not s['membership']['grant_holder_present'])
            assert b.request('start_runtime')['connection']['state']=='joined'
            a.close()
            a = device('creator', first_seed)
            assert a.identity['id'] == first_id
            # Leave cleared the intent to return: the creator comes back through its invitation
            # and, as the creator, holds every privilege again.
            assert a.request('join', invitation=invitation, reception=url)['ok']
            holds(a, 'grant', 'on_air', 'ban')
            control.wait(a, lambda s: b.identity['id'] in s['membership']['participants'])
            # The returning creator keeps its original Session identity.
            assert a.request('snapshot')['membership']['session'] == b.request('snapshot')['membership']['session']
            assert a.request('grant_privilege',peer=b.identity['id'],privilege='grant')['ok']
            holds(b,'grant','on_air')
            assert b.request('take_privilege', peer=first_id, privilege='grant')['ok']
            holds(a, 'on_air', 'ban')
            assert a.request('take_privilege', peer=c.identity['id'], privilege='on_air') == {'error': 'grant_required'}
            # ban is its own privilege: grant alone cannot ban, but a grant
            # holder's own request for it needs nobody else.
            assert b.request('ban',peer=c.identity['id'],banned=True)=={'error':'ban_privilege_required'}
            assert b.request('request_privilege',privilege='ban')['ok']
            holds(b,'grant','on_air','ban')
            assert b.request('ban',peer=c.identity['id'],banned=True)['ok']
            # The banned Device leaves and forgets its return link; the others stay.
            deadline = time.monotonic() + 10
            while c.request('session_status') != {'state': 'idle'}:
                assert time.monotonic() < deadline
                time.sleep(.1)
            for d in (a, b):
                assert d.request('session_status')['state'] == 'authorized'
            assert not c.request('saved_sessions')['return_link']
            saved_seed=c.seed;c.close();c=device('third',saved_seed);c.request('start_app')
            assert c.request('session_status')=={'state':'idle'}
            print('PASS: requested privileges; shared grant; creator return; acquired clock continues with on-air Devices and no online grant holder; giving up grant; Ban needs its own privilege and sends the banned Device away (software timing only)')
            # Stop the VMs before their state folder is removed (Windows keeps
            # open files locked, so cleanup would otherwise fail).
            for d in devices:
                d.close()
    finally:
        for d in devices:
            d.close()
        reception.terminate()
        reception.wait(timeout=5)

if __name__ == '__main__':
    main()
