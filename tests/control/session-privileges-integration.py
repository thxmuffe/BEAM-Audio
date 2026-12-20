"""Three real local Devices: requested privileges, shared grant, return and Ban."""
import importlib.util
from contextlib import ExitStack
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
from local_sntp import SntpServer

HERE = Path(__file__).resolve().parent

def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

ROOT = HERE.parents[1]
CLI = ROOT / "scripts/cli" / ("beamaudio.cmd" if os.name == "nt" else "beamaudio")


class Device:
    """Real persistent Device, started and accessed only through the public CLI."""
    def __init__(self, name, env):
        self.name, self.env, self.closed = name, env, False
        started = self.run("new", "device", "--devicename", name)
        assert started.returncode == 0, (name, started.stderr)
        self.identity = {"id": self.request("snapshot")["device"]}
        assert self.request("debug", enabled=True)["error"] is None

    def run(self, *args):
        return subprocess.run([str(CLI), *args], env=self.env, cwd=ROOT,
                              capture_output=True, text=True, timeout=60)

    def request(self, method, **fields):
        done = self.run("call", "device", "--devicename", self.name,
                        "--request", json.dumps(dict(method=method, **fields)))
        if done.returncode:
            reply = json.loads(done.stderr)
            assert "error" in reply, reply
            return reply
        return json.loads(done.stdout)

    def close(self):
        if not self.closed:
            done = self.run("stop", "device", "--devicename", self.name, "--timeout", "10s")
            if done.returncode:
                # Cleanup must also cover a hung or already stopped test Device.
                done = self.run("kill", "device", "--devicename", self.name)
            assert done.returncode == 0, (self.name, done.stderr)
            self.closed = True


def wait(device, predicate, seconds=25):
    deadline = time.monotonic() + seconds
    while True:
        snapshot = device.request("snapshot")
        if predicate(snapshot):
            return snapshot
        assert time.monotonic() < deadline, {k: snapshot.get(k) for k in ('session', 'clock', 'error')}
        time.sleep(.1)


local_reception = load('local_reception', HERE.parent / 'Reception/local_reception.py')

def main():
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    devices = []
    reception = local_reception.start_reception(port)
    sntp = SntpServer()
    try:
        with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as state, ExitStack() as cleanup:
            settings = Path(state) / 'device.config'
            settings.write_text('{runtime,#{clock_reference => {ntp,"127.0.0.1",' + str(sntp.port) + '}}}.\n')
            env = dict(os.environ, BA_CLI_HOME=state, BA_DEFAULT_SETTINGS=str(settings))
            def device(name):
                d = Device(name, env)
                devices.append(d)
                cleanup.callback(d.close)
                return d
            NAMED = {'grant', 'on_air', 'ban'}
            def holds(d, *wanted):
                return wait(d, lambda s: s['session']['state'] == 'authorized'
                                    and NAMED & set(s['session']['privileges']) == set(wanted))
            def knows_grant(d, holder):
                # Privileges are promises every Device hears (PLAN 4d).
                return wait(d, lambda s: holder.identity['id'] in s['session']['grant_holders'])
            def clocks(*ds):
                started=time.monotonic();deadline=started+10;trace=[]
                def view(d):
                    c=d.request('snapshot')['clock'];return (c['state'],c['role'],str(c.get('master'))[:6],c.get('filter_reset_reason'),c.get('filter_sample_count'))
                while not all(d.request('snapshot')['clock']['state']=='synchronized' for d in ds):
                    v=[view(d) for d in ds]
                    if not trace or trace[-1][1]!=v:trace.append((round(time.monotonic()-started,1),v))
                    # On failure: final clocks, membership views and the state timeline.
                    assert time.monotonic()<deadline, ([(d.identity["id"][:8],d.request('snapshot')['clock'],
                        {k:d.request('snapshot')['session'].get(k) for k in ('privileges','participants','state')}) for d in ds],trace)
                    time.sleep(.05)
            def told(d, subject, text, level='info'):
                # Info and debug entries are derived locally by every Device, never sent.
                deadline=time.monotonic()+10
                while not any(m.get('level')==level and m['sender']==subject.identity['id'] and m['text']==text for m in d.request('snapshot')['messages']):
                    assert time.monotonic()<deadline, (text, d.request('snapshot')['messages'])
                    time.sleep(.05)
            url = f'ws://127.0.0.1:{port}/reception'
            a = device('creator')
            assert a.request('create_session', name='Test gathering', receptions=[url])['error'] is None
            wait(a, lambda s: s['receptions']['connections'][url]['connected'])
            holds(a, 'grant', 'on_air', 'ban')
            invitation = a.request('invitation')['result']
            b, c = device('second'), device('third')
            for d in (b, c):
                assert d.request('join_session', invitation=invitation, reception=url)['error'] is None
                holds(d)
                # Requests go to grant holders this Device is paired with now.
                wait(d, lambda s: a.identity['id'] in s['session']['participants'])
            # Every privilege is requested; a grant holder answers.
            assert b.request('request_privilege',privilege='on_air')['error'] is None
            wait(a,lambda s: s['session']['requests'].get(b.identity['id']) == ['on_air'])
            # Both the asking Device and the one that can answer see the request in chat.
            # Requests and on-air grants are debug entries (shown with debug messages on).
            told(a, b, 'asks to go on air', 'debug'); told(b, b, 'asks to go on air', 'debug')
            assert a.request('decline_privilege',device=b.identity['id'],privilege='on_air')['error'] is None
            # The answer is gossip, recorded by the Session in its own time.
            wait(a,lambda s: b.identity['id'] not in s['session']['requests'])
            wait(b,lambda s: b.identity['id'] not in s['session']['requests'])
            assert c.request('decline_privilege',device=b.identity['id'],privilege='on_air')['error'] == 'Only a Device with the grant privilege can change privileges.'
            assert b.request('request_privilege',privilege='on_air')['error'] is None
            wait(a,lambda s: s['session']['requests'].get(b.identity['id']) == ['on_air'])
            assert a.request('grant_privilege',device=b.identity['id'],privilege='on_air')['error'] is None
            holds(b,'on_air')
            for d in (a, b): told(d, b, 'can now go on air', 'debug')
            assert a.request('take_privilege',device=b.identity['id'],privilege='on_air')['error'] is None
            holds(b)
            # Losing a privilege is debug-level: never an info entry.
            for d in (a, b, c): assert not any(m['text']=='can no longer go on air' and m.get('level')!='debug' for m in d.request('snapshot')['messages'])
            # The answer is gossip, recorded by the Session in its own time.
            wait(a,lambda s: b.identity['id'] not in s['session']['requests'])
            # The grant holder's own policy answers on-air requests: no, then always.
            assert a.request('policy',key='on_air_requests',value='no')['error'] is None
            assert c.request('request_privilege',privilege='on_air')['error'] is None
            told(a, c, 'asks to go on air', 'debug')
            wait(c,lambda s: c.identity['id'] not in s['session']['requests'])
            holds(c)
            assert a.request('policy',key='on_air_requests',value='always')['error'] is None
            wait(a, lambda s: c.identity['id'] not in s['session']['requests'])
            assert c.request('request_privilege',privilege='on_air')['error'] is None
            holds(c,'on_air')
            assert a.request('take_privilege',device=c.identity['id'],privilege='on_air')['error'] is None
            holds(c)
            assert a.request('policy',key='on_air_requests',value='ask')['error'] is None
            assert b.request('request_privilege',privilege='on_air')['error'] is None
            assert a.request('grant_privilege',device=b.identity['id'],privilege='on_air')['error'] is None
            holds(b, 'on_air')
            assert b.request('ban_device',device=c.identity['id'],banned=True)['error'] == 'This Device may not ban Devices.'
            assert b.request('grant_privilege', device=c.identity['id'], privilege='on_air')['error'] == 'Only a Device with the grant privilege can change privileges.'
            assert a.request('grant_privilege', device=b.identity['id'], privilege='grant')['error'] is None
            holds(b, 'grant', 'on_air')
            knows_grant(c, b)
            clocks(a, b, c)
            # A join is a new signed member, shown once; link presence is debug-only.
            told(a, b, 'joined the Session'); told(a, c, 'joined the Session')
            assert sum(m['text']=='joined the Session' and m['sender']==b.identity['id'] for m in a.request('snapshot')['messages'])==1
            assert not any(m['text'] in ('is here','is online') and m.get('level')!='debug' for d in (a, b, c) for m in d.request('snapshot')['messages'])
            timeline=b.request('snapshot')['clock']['timeline']
            first_id = a.identity['id']
            assert a.request('leave_session')['error'] is None
            assert b.request('grant_privilege', device=c.identity['id'], privilege='on_air')['error'] is None
            holds(c, 'on_air')
            clocks(b, c)
            assert b.request('snapshot')['clock']['timeline']==timeline
            assert c.request('snapshot')['clock']['timeline']==timeline
            # Giving up grant does not stop an on-air Device or its clock service.
            assert b.request('take_privilege',device=b.identity['id'],privilege='grant')['error'] is None
            holds(b,'on_air')
            clocks(b, c)
            assert b.request('snapshot')['clock']['timeline']==timeline
            # Reachability is Reception's report (refreshed every 2 s), not live pairing.
            wait(b, lambda s: not s['session']['grant_holder_present'])
            assert b.request('snapshot')['connection']['state']=='joined'
            a.close()
            a = device('creator')
            assert a.identity['id'] == first_id
            # Leave cleared the intent to return: the creator comes back through its invitation
            # and, as the creator, holds every privilege again.
            assert a.request('join_session', invitation=invitation, reception=url)['error'] is None
            holds(a, 'grant', 'on_air', 'ban')
            wait(a, lambda s: b.identity['id'] in s['session']['participants'])
            # The returning creator keeps its original Session identity.
            assert a.request('snapshot')['session']['session'] == b.request('snapshot')['session']['session']
            assert a.request('grant_privilege',device=b.identity['id'],privilege='grant')['error'] is None
            holds(b,'grant','on_air')
            assert b.request('take_privilege', device=first_id, privilege='grant')['error'] is None
            holds(a, 'on_air', 'ban')
            assert a.request('take_privilege', device=c.identity['id'], privilege='on_air')['error'] == 'Only a Device with the grant privilege can change privileges.'
            # ban is its own privilege: grant alone cannot ban, but a grant
            # holder's own request for it needs nobody else.
            assert b.request('ban_device',device=c.identity['id'],banned=True)['error'] == 'This Device may not ban Devices.'
            assert b.request('request_privilege',privilege='ban')['error'] is None
            holds(b,'grant','on_air','ban')
            assert b.request('ban_device',device=c.identity['id'],banned=True)['error'] is None
            # The banned Device leaves and forgets its return link; the others stay.
            deadline = time.monotonic() + 10
            while c.request('snapshot')['session']['state'] != 'idle':
                assert time.monotonic() < deadline
                time.sleep(.1)
            for d in (a, b):
                assert d.request('snapshot')['session']['state'] == 'authorized'
            # Restart the same saved identity: Ban must have cleared auto-return.
            c.close(); c = device('third')
            assert c.request('snapshot')['session']['state'] == 'idle'
            print('PASS: requested privileges; shared grant; creator return; acquired clock continues with on-air Devices and no online grant holder; giving up grant; Ban needs its own privilege and sends the banned Device away (software timing only)')
            # Stop the VMs before their state folder is removed (Windows keeps
            # open files locked, so cleanup would otherwise fail).
            for d in devices:
                d.close()
    finally:
        sntp.close()
        reception.terminate()
        reception.wait(timeout=5)

if __name__ == '__main__':
    main()
