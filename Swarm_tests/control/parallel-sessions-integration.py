"""Two concurrent Sessions per Device through one local Reception connection.
Run after rebar3 compile at the core root. Uses disposable keys and state.
"""
from pathlib import Path
import subprocess,os,json,tempfile,socket,importlib.util,shutil,time,queue,threading
core=Path(__file__).resolve().parents[2]
output=core/'builds/intermediates/session-check';output.mkdir(parents=True,exist_ok=True)
subprocess.run([shutil.which('erlc'),'-Werror','-o',str(output),str(core/'Swarm_tests/control/ba_sessions_probe.erl')],check=True)
spec=importlib.util.spec_from_file_location('local_reception',core/'Swarm_tests/Reception/local_reception.py');local_reception=importlib.util.module_from_spec(spec);spec.loader.exec_module(local_reception);local_reception.ERL=Path(shutil.which('erl'))
class Device:
 def __init__(self,state,seed):
  self.q=queue.Queue();self.p=subprocess.Popen(['erl','+S','2','-noshell','-pa',str(output),*map(str,(core/'builds/intermediates/control/default/lib').glob('*/ebin')),'-s','ba_sessions_probe','main'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,env=dict(os.environ,BA_STATE_DIR=state,BA_IDENTITY_SEED=seed))
  def read():
   for line in self.p.stdout:
    try:self.q.put(json.loads(line))
    except:pass
  threading.Thread(target=read,daemon=True).start()
 def req(self,method,**kwargs):
  self.p.stdin.write(json.dumps(dict(method=method,**kwargs))+'\n');self.p.stdin.flush();r=self.q.get(timeout=28);assert not r.get('error'),r;return r
 def wait(self,slot,test):
  deadline=time.monotonic()+22
  while time.monotonic()<deadline:
   r=self.req('snapshot',session=slot)
   if test(r):return r
   time.sleep(.1)
  raise AssertionError(r)
 def close(self):
  if self.p.poll() is None:self.p.stdin.close();self.p.wait(timeout=8)
with socket.socket() as sock:sock.bind(('127.0.0.1',0));port=sock.getsockname()[1]
reception=local_reception.start_reception(port);devices=[]
try:
 with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as state:
  a=Device(str(Path(state)/'a'),'14'*32);b=Device(str(Path(state)/'b'),'15'*32);devices=[a,b]
  url=f'ws://127.0.0.1:{port}/reception';aslots=[];bslots=[];links=[]
  for name in ['One','Two']:
   aid=a.req('list_sessions')['sessions'][0]['id'] if name=='One' else a.req('new_session')['session_id']
   ra=a.req('create_session',session=aid,name=name,receptions=[url])
   aid=ra['session_id'];aslots.append(aid)
   if aid!='default':assert ra['session']['session']==aid
   a.wait(aid,lambda s:s['receptions']['connections'][url]['connected'])
   link=a.req('invitation',session=aid)['result'];links.append(link)
   bid=b.req('new_session')['session_id']
   b.req('capability',session=bid,capability='microphone',enabled=True)
   rb=b.req('join_session',session=bid,invitation=link);bid=rb['session_id'];bslots.append(bid)
   assert b.wait(bid,lambda s:s['session']['state']=='authorized')['consent']['microphone']
   a.wait(aid,lambda s:len(s['devices'])==2 and all(d['state']=='authorized' for d in s['devices']))
   b.wait(bid,lambda s:len(s['devices'])==2 and all(d['state']=='authorized' for d in s['devices']))
  assert a.req('snapshot',session=aslots[0])['device']==a.req('snapshot',session=aslots[1])['device']
  assert a.req('connections')['count']==b.req('connections')['count']==1
  print('PASS: two concurrent Sessions, shared Device identity and one authenticated socket per Device',flush=True)
  a.req('send',session=aslots[0],text='Only One')
  b.wait(bslots[0],lambda s:any(m['text']=='Only One' for m in s['messages']))
  assert not any(m['text']=='Only One' for m in b.req('snapshot',session=bslots[1])['messages'])
  # Consent gates are Device-wide (user rule, 2026-11-16): one Session's change applies to all.
  a.req('capability',session=aslots[0],capability='microphone',enabled=True)
  assert a.req('snapshot',session=aslots[1])['consent']['microphone']
  # So is on air (user rule, 2026-12-23): it applies to every open Session, and one opened later follows.
  def wanted(on,*slots):
   for slot in slots:a.wait(slot,lambda s:s['consent']['broadcast']==on)
  wanted(False,*aslots)
  a.req('capability',session=aslots[0],capability='broadcast',enabled=True);wanted(True,*aslots)
  a.req('close_session',session=aslots[0])
  late=a.req('new_session')['session_id'];late=a.req('join_session',session=late,invitation=links[0])['session_id']
  assert late==aslots[0];wanted(True,*aslots)
  a.req('capability',session=aslots[1],capability='broadcast',enabled=False);wanted(False,*aslots)
  print('PASS: on air applies to every open Session, also one opened later',flush=True)
  a.req('close_session',session=aslots[0]);assert a.req('connections')['count']==1
  a.req('send',session=aslots[1],text='Two still works')
  b.wait(bslots[1],lambda s:any(m['text']=='Two still works' for m in s['messages']))
  print('PASS: chat isolation; Device-wide consent; closing one tab preserves delivery in another',flush=True)
  new=a.req('new_session')['session_id'];ra=a.req('join_session',session=new,invitation=links[0]);assert ra['session_id']==aslots[0];a.wait(aslots[0],lambda s:'grant' in s['session'].get('privileges',[]))
  print('PASS: closed grant holder returns through its link with saved privileges',flush=True)
  a.close();a=Device(str(Path(state)/'a'),'14'*32);devices.append(a)
  a.wait(aslots[0],lambda s:'grant' in s['session'].get('privileges',[]));a.wait(aslots[1],lambda s:'grant' in s['session'].get('privileges',[]))
  assert a.req('connections')['count']==1
  print('PASS: both open Sessions restore after full runtime restart')
  # Forget a closed named scope from another open Session. Its cached grant
  # must disappear without disturbing that other Session or changing identity.
  bid=b.req('snapshot',session=bslots[1])['device']
  second=b.req('snapshot',session=bslots[1])['session']['session']
  a.req('grant_privilege',session=aslots[1],device=bid,privilege='grant')
  b.wait(bslots[1],lambda s:'grant' in s['session'].get('privileges',[]))
  b.req('close_session',session=bslots[1])
  b.req('forget_saved_session',session=bslots[0],entry=second)
  assert second not in b.req('snapshot',session=bslots[0])['contacts']['sessions']
  b.req('send',session=bslots[0],text='One survives Forget')
  a.wait(aslots[0],lambda s:any(m['text']=='One survives Forget' for m in s['messages']))
  a.close();b.close();b=Device(str(Path(state)/'b'),'15'*32);devices.append(b)
  slot=b.req('new_session')['session_id'];r=b.req('join_session',session=slot,invitation=links[1])
  assert r['device']==bid
  assert 'grant' not in r['session']['privileges']
  print('PASS: Forget clears a closed named Session and cached grant, preserves another Session and keeps Device identity')
finally:
 for device in devices:device.close()
 reception.terminate();reception.wait(timeout=8)
