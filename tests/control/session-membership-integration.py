"""Membership through two independent local Receptions; no apps."""
import importlib.util
import shutil
import socket
import subprocess
import tempfile
import time
from pathlib import Path
HERE = Path(__file__).resolve().parent

def load(name,path):
    spec=importlib.util.spec_from_file_location(name,path)
    module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
    return module
control=load('control',HERE/'session-gossip-integration.py')
local_reception=load('local_reception',HERE.parent/'Reception/local_reception.py')
local_reception.ERL=Path(shutil.which('erl'))

def main():
    ports=[]
    for _ in range(2):
        with socket.socket() as sock:
            sock.bind(('127.0.0.1',0));ports.append(sock.getsockname()[1])
    receptions,runtimes=[],[]
    paths=list((control.ROOT/'builds/intermediates/control/default/lib').glob('*/ebin'))
    output=control.ROOT/'builds/intermediates/session-control-check';output.mkdir(parents=True,exist_ok=True)
    subprocess.run([shutil.which('erlc'),'-Werror','-o',str(output),str(HERE/'ba_session_probe.erl')],check=True)
    paths=[output,*paths]
    with tempfile.TemporaryDirectory() as state:
        def runtime(name,seed=None):
            r=control.Runtime(paths,seed=seed,state=str(Path(state)/name));runtimes.append(r);return r
        def authorized(r):
            return control.wait(r,lambda s:s['membership']['state']=='authorized')
        def sync(a,*members):
            for r in members: authorized(r)
        def present(a,b):
            # Each pair discovers and proves the link independently.
            for r,peer in ((a,b),(b,a)):
                control.wait(r,lambda s:peer.identity['id'] in s['membership']['participants'])
        def connect(a,b):
            # Met: each has heard the other's gossip.
            present(a,b)
            for r,peer in ((a,b),(b,a)):
                control.wait(r,lambda s:peer.identity['id'] in s['heard'])
        try:
            receptions.extend(local_reception.start_reception(p) for p in ports)
            urls=[f'ws://127.0.0.1:{p}/reception' for p in ports]
            a=runtime('authority');assert a.request('create',receptions=urls)['ok']
            control.wait(a,lambda s:all(d['connected'] for d in s['reception']['connections'].values()))
            original=a.request('snapshot')['membership'];members=[]
            invitation=a.request('invite')['value']
            for i in range(2):
                r=runtime(f'member{i}')
                assert r.request('join',invitation=invitation,reception=urls[i])['ok']
                authorized(r);members.append(r)
            x,y=members;sync(a,x,y)
            # Leaving does not consume the shared invitation either.
            assert y.request('leave_session')['ok']
            control.wait(a,lambda s:all(y.identity['id'] not in d.get('online',[]) for d in s['reception']['connections'].values()))
            # Presence ends with Leave; the link and any privileges remain.
            control.wait(a,lambda s:y.identity['id'] not in s['membership']['participants'])
            assert y.request('join_session',invitation=invitation)['ok']
            authorized(y);sync(a,x,y);connect(x,y)
            # Any joined Device may read another's public capabilities.
            assert x.request('capabilities',peer=y.identity['id'])['ok']
            sync(a,x,y);connect(x,y)
            assert x.request('capabilities',peer=y.identity['id'])['ok']
            assert y.request('capabilities',peer=x.identity['id'])['ok']
            # A single Reception worker or service failure cannot cascade into core
            # processes, links or the other Reception.
            connect(a,y)
            identities=[r.request('backend_ids') for r in (a,x,y)]
            for _ in range(3):
                assert a.request('reception_crash',reception=urls[0])['ok']
                control.wait(a,lambda s:s['reception']['connections'][urls[0]]['connected'])
            receptions[0].kill();receptions[0].wait(timeout=5)
            time.sleep(.5)
            assert x.request('capabilities',peer=y.identity['id'])['ok']
            for r,old in zip((a,x,y),identities):assert r.request('backend_ids')==old
            receptions[0]=local_reception.start_reception(ports[0])
            control.wait(a,lambda s:s['reception']['connections'][urls[0]]['connected'])
            control.wait(x,lambda s:s['reception']['connections'][urls[0]]['connected'])
            old_id = x.identity['id']
            connect(a, x)
            # Forget is local: the path closes and neighbour repair may find the Device again.
            assert a.request('forget',peer=old_id)['ok']
            assert a.request('forget',peer=a.identity['id'])=={'error':'unknown_device'}
            assert x.request('session_status').get('state')=='authorized'
            # A ban sends the Device away (its Session runtime stops); Unban lets it return.
            assert a.request('ban',peer=old_id,banned=True)['ok']
            end=time.monotonic()+25
            while x.request('session_status').get('state')!='idle':
                assert time.monotonic()<end,'banned Device kept its Session'
                time.sleep(.1)
            assert a.request('ban',peer=old_id,banned=False)['ok']
            assert x.request('join_session',invitation=invitation)['ok']
            control.wait(x,lambda s:s['membership']['state']=='authorized')
            # Leaving tears down each Device's Session runtime.
            x.close()
            for r in (a,y):assert r.request('leave_session')['ok']
            end=time.monotonic()+15
            for r in (a,y):
                while True:
                    lifecycle=r.request('lifecycle')
                    if lifecycle['session']=={'state':'idle'}:
                        # Reception sockets are shared by the Device and outlive one Session.
                        assert lifecycle['live']==[] and not lifecycle['transient_state'],lifecycle
                        break
                    assert time.monotonic()<end,lifecycle
                    time.sleep(.1)
            print('PASS: shared invitation admits distinct Devices; leave/rejoin; Forget is local; a banned Device leaves and returns after Unban; two independent Receptions; signed reads; Reception failure isolation; ephemeral teardown; no OTP distribution or apps')
        finally:
            for r in runtimes:r.close()
            for d in receptions:
                d.terminate()
                try:d.wait(timeout=5)
                except subprocess.TimeoutExpired:d.kill();d.wait()
if __name__=='__main__':main()
