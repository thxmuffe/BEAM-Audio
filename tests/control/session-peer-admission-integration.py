"""Joining needs only the link and whoever is present; no apps.

The creator gives `grant`, then goes offline. A newcomer hears the new grant
holder's promise (PLAN 4d: privileges are promises nobody verifies).
Devices that arrive at an empty Session participate without privileges and
discover each other. Leaving and returning alone keeps a privilege.
"""
import importlib.util
import shutil
import socket
import subprocess
import tempfile
from pathlib import Path
HERE = Path(__file__).resolve().parent

def load(name,path):
    spec=importlib.util.spec_from_file_location(name,path)
    module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
    return module
control=load('control',HERE/'session-gossip-integration.py')
local_reception=load('local_reception',HERE.parent/'Reception/local_reception.py')
local_reception.ERL=Path(shutil.which('erl'))
ADMIN={'grant','on_air','ban'}

def main():
    with socket.socket() as sock:
        sock.bind(('127.0.0.1',0));port=sock.getsockname()[1]
    paths=list((control.ROOT/'builds/intermediates/control/default/lib').glob('*/ebin'))
    output=control.ROOT/'builds/intermediates/session-control-check';output.mkdir(parents=True,exist_ok=True)
    subprocess.run([shutil.which('erlc'),'-Werror','-o',str(output),str(HERE/'ba_session_probe.erl')],check=True)
    paths=[output,*paths];runtimes=[];reception=None
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as state:
        def runtime(name,seed=None):
            r=control.Runtime(paths,seed=seed,state=str(Path(state)/name));runtimes.append(r);return r
        def member(r):return r.request('snapshot')['membership']
        def joined(r,link):
            assert r.request('join',invitation=link,reception=url)['ok']
            control.wait(r,lambda s:s['membership']['state']=='authorized')
        def meet(*rs):
            for r in rs:
                others={o.identity['id'] for o in rs if o is not r}
                control.wait(r,lambda s:others<=set(s['membership']['participants']))
        def same_holders(*rs):
            control.wait(rs[0],lambda s:all(set(member(o)['grant_holders'])==set(s['membership']['grant_holders']) for o in rs[1:]))
        try:
            reception=local_reception.start_reception(port);url=f'ws://127.0.0.1:{port}/reception'
            a=runtime('creator');assert a.request('create',receptions=[url])['ok']
            link=a.request('invite')['value'];session=member(a)['session']
            assert link.startswith('beamaudio://s/'),'expected a v6 link'
            b,c=runtime('b'),runtime('c')
            for r in (b,c):joined(r,link)
            meet(a,b,c)
            for r in (b,c):assert not ADMIN&set(member(r)['privileges'])
            assert a.request('grant_privilege',peer=b.identity['id'],privilege='grant')['ok']
            control.wait(b,lambda s:'grant' in s['membership']['privileges'])
            same_holders(a,b,c)
            # The creator leaves; the delegated grant holder administers alone.
            # The probe halts without telling anyone, like a crash: lookups notice.
            a.close()
            for r in (b,c):control.wait(r,lambda s:a.identity['id'] not in s['membership']['participants'])
            assert b.request('grant_privilege',peer=c.identity['id'],privilege='on_air')['ok']
            control.wait(c,lambda s:'on_air' in s['membership']['privileges'])
            # A newcomer that never met the creator hears b's promise.
            d=runtime('d');joined(d,link);meet(b,c,d);same_holders(b,c,d)
            view=member(d)
            assert b.identity['id'] in view['grant_holders'],view
            assert not ADMIN&set(view['privileges']),view
            # Everyone leaves. Arrivals at the empty Session participate without
            # privileges, keep its ID and find each other through Reception.
            c_seed=c.seed
            for r in (b,c,d):r.close()
            e,f=runtime('e'),runtime('f')
            joined(e,link)
            assert member(e)['session']==session and member(e)['participants']==[]
            joined(f,link);meet(e,f)
            for r in (e,f):assert not ADMIN&set(member(r)['privileges'])
            # c returns: its saved policy restores on_air without a grant holder present.
            c=runtime('c',c_seed);joined(c,link);meet(c,e,f)
            assert 'on_air' in member(c)['privileges']
            same_holders(c,e,f)
            print('PASS: v6 link; pairwise admission without a hub; vanished Device pruned; creator offline; delegated grant accepted by a newcomer; '
                  'empty Session keeps its ID and grants nothing; returning Device keeps on_air')
        finally:
            for r in runtimes:r.close()
            if reception:
                reception.terminate()
                try:reception.wait(timeout=5)
                except subprocess.TimeoutExpired:reception.kill();reception.wait()
if __name__=='__main__':main()
