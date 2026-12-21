"""Public CLI regression: the /ai assistant's tools. A Device describes what
its assistant may do (assistant_spec) and runs its tool calls itself
(assistant_tool): reads in any turn, actions only in a turn the owner started.
A ban asked for from someone's Chat message is refused and nobody is banned;
the same ban in the owner's turn goes through."""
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
        with tempfile.TemporaryDirectory(ignore_cleanup_errors=True, prefix='assistant-tools-cli-') as home:
            env = dict(os.environ, BA_CLI_HOME=home, BA_DEFAULT_SETTINGS='')
            if os.name=='nt':
                env['PATH'] = str(otp)+os.pathsep+env.get('PATH','')
            def cli(*args, request=None, check=True):
                result = subprocess.run([executable,str(CORE/'src/cli/beamaudio.escript'),*args],
                    env=env, input=json.dumps(request) if request is not None else None,
                    text=True, capture_output=True, encoding='utf-8',timeout=40)
                if check:
                    assert result.returncode==0, f'CLI command failed: {args[0]}, exit {result.returncode}'
                return result
            def api(device_name,method,**fields):
                result=cli('call','device','--devicename',device_name,request=dict(method=method,**fields),check=False)
                for line in reversed((result.stdout+'\n'+result.stderr).splitlines()):
                    try:
                        value=json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    if isinstance(value,dict):return value
                raise AssertionError(f'CLI returned no JSON for public method {method}')
            def tool(device_name,method,owner,**params):
                call=dict(name='device',arguments=dict(method=method,params=params),owner=owner)
                reply=api(device_name,'assistant_tool',call=call)
                assert reply['error'] is None, reply['error']
                return reply['result']
            def wait(name,predicate):
                deadline=time.monotonic()+20
                while True:
                    snap=api(name,'snapshot')
                    if predicate(snap):return snap
                    assert time.monotonic()<deadline, 'Public Device state did not converge'
                    time.sleep(.1)
            try:
                for name in ('owner','other'):
                    names.append(name)
                    cli('new','device','--devicename',name,'--wait','endpoint','--timeout','20s')
                ids={name:api(name,'snapshot')['device'] for name in names}
                assert not api('owner','create_session',name='Assistant tools test',receptions=[f'ws://127.0.0.1:{port}/reception'])['error']
                invitation=api('owner','invitation')['result']
                assert not api('other','join_session',invitation=invitation)['error']
                wait('other',lambda s:s['session']['state']=='authorized')
                # What the assistant gets: two tools and every command, invitation left out.
                described=api('owner','assistant_spec')['result']
                assert [t['name'] for t in described['tools']]==['device','wait_for_chat']
                assert '- ban_device (action)' in described['instructions'] and '- invitation' not in described['instructions']
                # Reads run in any turn.
                assert tool('owner','snapshot',False)['ok']
                read=tool('owner','connection_graph',False)
                assert read['ok'], read
                # A ban from someone's Chat message: refused, nobody banned.
                refused=tool('owner','ban_device',False,device=ids['other'],banned=True)
                assert refused=={'ok':False,'error':'owner_only'}, refused
                assert tool('owner','invitation',True)=={'ok':False,'error':'unknown_command'}
                assert tool('owner','ban_device',True,device=ids['other'])['error']=='missing_params: banned'
                time.sleep(2)
                assert api('other','snapshot')['session']['state']=='authorized'
                assert ids['other'] not in api('owner','snapshot').get('banned',[])
                # The same ban in the owner's turn goes through, as the window's own would.
                done=tool('owner','ban_device',True,device=ids['other'],banned=True)
                assert done['ok'], done
                wait('other',lambda s:s['session']['state']=='idle')
                print('PASS: public CLI assistant tools: spec has two tools and every command but invitation; reads run in any turn; a ban from a Chat turn is refused with owner_only and nobody is banned; the owner\'s ban goes through')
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
