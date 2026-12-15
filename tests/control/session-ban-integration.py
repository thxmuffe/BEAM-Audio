"""Public CLI regression: a ban holder bans Devices, including the grant
holder, without being able to change privileges; others are refused. A banned
Device leaves, and the others do not take it back until it is unbanned."""
from pathlib import Path
import importlib.util
import json
import os
import shutil
import socket
import subprocess
import tempfile
import time

CORE = Path(__file__).resolve().parents[2]


def main():
    spec = importlib.util.spec_from_file_location('local_reception', CORE/'tests/Reception/local_reception.py')
    local_reception = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(local_reception)
    otp = CORE/'builds/intermediates/Windows/otp/bin'
    executable = str(otp/'escript.exe') if os.name=='nt' else 'escript'
    local_reception.ERL = otp/'erl.exe' if os.name=='nt' else Path(shutil.which('erl') or 'erl')
    with socket.socket() as probe:
        probe.bind(('127.0.0.1',0))
        port = probe.getsockname()[1]
    reception = local_reception.start_reception(port)
    names = []
    try:
        with tempfile.TemporaryDirectory(ignore_cleanup_errors=True, prefix='session-ban-cli-') as home:
            env = dict(os.environ, BA_CLI_HOME=home, BA_DEFAULT_SETTINGS='')
            if os.name=='nt':
                env['PATH'] = str(otp)+os.pathsep+env.get('PATH','')
            def cli(*args, request=None, check=True):
                result = subprocess.run([executable,str(CORE/'src/cli/beamaudio.escript'),*args],
                    env=env, input=json.dumps(request) if request is not None else None,
                    text=True, capture_output=True, encoding='utf-8',timeout=40)
                if check:
                    # Never include commands, requests, invitations or full snapshots.
                    assert result.returncode==0, f'CLI command failed: {args[0]}, exit {result.returncode}'
                return result
            def api(device_name,method,**fields):
                result=cli('call','device','--devicename',device_name,request=dict(method=method,**fields),check=False)
                # API denials are deliberately nonzero and JSON on stderr.
                for line in reversed((result.stdout+'\n'+result.stderr).splitlines()):
                    try:
                        value=json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    if isinstance(value,dict):return value
                raise AssertionError(f'CLI returned no JSON for public method {method}')
            def wait(name,predicate):
                deadline=time.monotonic()+20
                while True:
                    snap=api(name,'snapshot')
                    if predicate(snap):return snap
                    assert time.monotonic()<deadline, 'Public Device state did not converge'
                    time.sleep(.1)
            try:
                for name in ('creator','banner','target','independent'):
                    names.append(name)
                    cli('new','device','--devicename',name,'--wait','endpoint','--timeout','20s')
                ids={name:api(name,'snapshot')['device'] for name in names}
                assert not api('creator','create_session',name='Local ban test',receptions=[f'ws://127.0.0.1:{port}/reception'])['error']
                invitation=api('creator','invitation')['result']
                for name in names[1:]:
                    assert not api(name,'join_session',invitation=invitation)['error']
                    wait(name,lambda s:s['session']['state']=='authorized')
                denied=api('target','ban_device',device=ids['banner'],banned=True)
                assert denied['error']=='This Device may not ban Devices.'
                # Forget needs no privilege and stays on this Device.
                assert not api('target','forget_device',device=ids['banner'])['error']
                assert api('banner','snapshot')['session']['state']=='authorized'
                assert not api('creator','grant_privilege',device=ids['banner'],privilege='ban')['error']
                wait('banner',lambda s:'ban' in s['session']['privileges'])
                assert 'grant' not in api('banner','snapshot')['session']['privileges']
                assert api('banner','grant_privilege',device=ids['target'],privilege='grant')['error']=='Only a Device with the grant privilege can change privileges.'
                def connected(local, peer):
                    wait(local,lambda s:s.get('direct',{}).get(ids[peer],{}).get('state')=='connected')
                for target in ('target','creator'):
                    # Forget closes a path. Authorization alone does not prove it has reopened.
                    connected('banner',target)
                    connected(target,'banner')
                    assert not api('banner','ban_device',device=ids[target],banned=True)['error']
                    wait(target,lambda s:s['session']['state']=='idle')
                    assert api('banner','snapshot')['session']['state']=='authorized'
                    wait('independent',lambda s,t=ids[target]:t in s.get('banned',[]) and t not in s.get('connected_this_run',[]))
                # A banned Device that rejoins is not taken back: nobody lists it.
                assert not api('target','join_session',invitation=invitation)['error']
                end=time.monotonic()+5
                while time.monotonic()<end:
                    for name in ('banner','independent'):
                        assert ids['target'] not in [d['id'] for d in api(name,'snapshot')['devices']]
                    time.sleep(.25)
                # Unban: the Device may come back.
                assert not api('banner','ban_device',device=ids['creator'],banned=False)['error']
                wait('independent',lambda s:ids['creator'] not in s.get('banned',[]))
                assert not api('creator','join_session',invitation=invitation)['error']
                wait('creator',lambda s:s['session']['state']=='authorized')
                connected('independent','creator')
                print('PASS: public CLI ban holder bans Devices and the grant holder, stays in the Session, cannot change privileges; Forget is local; a banned Device is not taken back; return after Unban; a Device without ban is refused')
            finally:
                for name in reversed(names):
                    stopped=cli('stop','device','--devicename',name,'--timeout','5s',check=False)
                    if stopped.returncode:
                        cli('kill','device','--devicename',name,check=False)
    finally:
        reception.terminate()
        try:reception.wait(timeout=5)
        except subprocess.TimeoutExpired:reception.kill();reception.wait()


if __name__=='__main__':
    main()
