"""Public CLI regression: long Chat lines and debug lines. A line longer than
one gossip record goes in parts and arrives whole, as one message; a debug line
(an assistant's reply) arrives as debug and is never run as a command; a line
over 16 parts is refused."""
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
        with tempfile.TemporaryDirectory(ignore_cleanup_errors=True, prefix='chat-long-lines-cli-') as home:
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
                assert not api('owner','create_session',name='Chat long lines test',receptions=[f'ws://127.0.0.1:{port}/reception'])['error']
                invitation=api('owner','invitation')['result']
                assert not api('other','join_session',invitation=invitation)['error']
                wait('other',lambda s:s['session']['state']=='authorized')
                def seen(name,text):
                    return [m for m in api(name,'snapshot')['messages'] if m.get('text')==text and m.get('sender')==ids['owner']]
                # A line of 7 parts: 4000 characters, 5000 bytes, cut only between characters.
                long='Ä'*1000+'abc'*1000
                assert 800*6<len(long.encode())<=800*7
                assert not api('owner','send',text=long)['error']
                wait('other',lambda s:any(m.get('text')==long for m in s['messages']))
                [line]=seen('other',long)
                assert line.get('level') is None, line
                # A debug line is kept as debug, and is never run as a command.
                assert not api('owner','send',text='/calibrate',level='debug')['error']
                wait('other',lambda s:any(m.get('text')=='/calibrate' for m in s['messages']))
                [debug]=seen('other','/calibrate')
                assert debug['level']=='debug', debug
                assert not any('calibration' in (m.get('text') or '') for m in api('owner','snapshot')['messages'])
                # Over 16 parts is refused, and nothing is sent.
                too_long='x'*12801
                assert api('owner','send',text=too_long)['error']
                time.sleep(1)
                assert not seen('other',too_long)
                print('PASS: public CLI Chat: a 5000-byte line arrives whole as one message; a debug line arrives as debug and is not run as a command; a line over 12800 bytes is refused')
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
