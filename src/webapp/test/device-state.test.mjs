import test from 'node:test';
import assert from 'node:assert/strict';
import {escapeHTML,isActive,has,canGrant,canBan,capabilityStatus} from '../shared/device-state.mjs';

test('accepted audio commands keep the confirmed look until the worker finishes',async()=>{
 const {audioWanted,onAirStatus,speakerStatus}=await import('../shared/device-state.mjs');
 const snap={session:{state:'authorized',privileges:['on_air']},consent:{broadcast:false,speaker:true},live:{muted:true},
  handler:{audio:{broadcast:{state:'disabled'},speaker:{state:'disabled'}},
   audio_controls:{current:{broadcast:{state:'pending',desired:true},speaker:{state:'pending',desired:true}}}}};
 assert.equal(audioWanted(snap,'broadcast',false),true);
 assert.equal(onAirStatus(snap).text,'STARTING…');
 assert.equal(onAirStatus(snap).look,'closed');
 assert.equal(speakerStatus(snap).look,'closed');
 snap.handler.audio_controls.current.speaker={state:'failed',error:'Mute was not confirmed'};
 assert.equal(speakerStatus(snap).title,'Mute was not confirmed');
 snap.handler.audio_controls.current.broadcast={state:'completed',desired:true};
 snap.consent.broadcast=true;
 snap.handler.audio.broadcast.state='running';
 assert.equal(onAirStatus(snap).text,'ON AIR');
 assert.equal(onAirStatus(snap).look,'open');
});

test('capture failure replaces the pending ON AIR label immediately',async()=>{
 const {onAirStatus}=await import('../shared/device-state.mjs');
 const snap={session:{state:'authorized',privileges:['on_air']},consent:{broadcast:true},
  handler:{audio:{broadcast:{state:'error',error:'Install the audio driver.'}},
   audio_controls:{current:{broadcast:{state:'pending',desired:true}}}}};
 const air=onAirStatus(snap);
 assert.equal(air.text,'OFF AIR');
 assert.equal(air.pending,false);
 assert.equal(air.title,'Install the audio driver.');
 snap.handler.audio_controls.current.broadcast={state:'failed',error:'Install the audio driver.'};
 assert.equal(onAirStatus(snap).text,'OFF AIR');
});

test('a playback approval names the requested direction and keeps its one-time ID',async()=>{
 const {consentRequests}=await import('../shared/device-state.mjs');
 const requests=consentRequests({configuration:{requests:[
  {key:'playback_control',id:'next-1',from:'A',direction:'next'},
  {key:'playback_control',id:'prev-2',from:'B',direction:'previous'},
  {key:'config_requests',id:'vol-3',from:'B',wants:'set the volume to 85%'}
 ]}});
 assert.deepEqual(requests.map(({id,text})=>[id,text]),[
  ['next-1','requests the next track in Music'],['prev-2','requests the previous track in Music'],['vol-3','asks you to set the volume to 85%']
 ]);
});
test('untrusted names/messages cannot become markup',()=>assert.equal(escapeHTML('<img src=x onerror="run()">'), '&lt;img src=x onerror=&quot;run()&quot;&gt;'));
test('runtime names distinguish handlers', async()=>{
 const {deviceName}=await import('../shared/device-state.mjs');
 const s={device:'self',device_name:'AVOIN | Web | 64416 | ABCDEF01',managed:{name:'AVOIN'},devices:[{id:'peer',name:'MacBook Air | 12345678'}]};
 assert.equal(deviceName(s,'self'),s.device_name);
 assert.equal(deviceName(s,'peer'),'MacBook Air | 12345678');
});

test('host names use the live Handler label and keep the owner name', async()=>{
 const {ownerName}=await import('../shared/device-state.mjs');
 assert.equal(ownerName({session:{owner:'host'},devices:[{id:'host',name:'MacBook Air | AABBCCDD'}]}),'MacBook Air | AABBCCDD');
 assert.equal(ownerName({connection:{owner:'host',owner_name:'AVOIN | Web | 50000 | ABCD1234'}}),'AVOIN | Web | 50000 | ABCD1234');
});

test('unsupported system capture does not imply unsupported speaker playback',()=>{
 const s={unavailable_capabilities:{broadcast:'Other-app audio sharing unavailable'},consent:{speaker:true},handler:{audio:{speaker:{state:'running'}}}};
 assert.equal(capabilityStatus(s,'broadcast'),'Other-app audio sharing unavailable');
 assert.equal(capabilityStatus(s,'speaker'),'Running');
});

test('partial delivery accepts the submitted chat without inventing delivery success',async()=>{const {acceptedSend}=await import('../shared/device-state.mjs');assert(acceptedSend({error:'some_recipients_unavailable'}));assert(!acceptedSend({error:'no_authorized_membership'}));});
test('permission waiting is plain language',()=>assert.equal(capabilityStatus({handler:{audio:{broadcast:{state:'waiting_for_privilege',error:'technical'}}}},'broadcast'),'Waiting for approval'));

test('the speaker list follows the system unless one is chosen',async()=>{
 const {speakerRows}=await import('../shared/device-state.mjs');
 const outputs=[{id:'a',name:'Laptop',onboard:true},{id:'b',name:'Denver',bluetooth:true},{id:'c',name:'TV',hdmi:true}];
 const rows=speakerRows({outputs,chosen:''});
 assert.deepEqual(rows.map(r=>[r.id,r.kind,r.checked]),[['','system',true],['a','onboard',false],['b','bluetooth',false],['c','hdmi',false]]);
 assert.equal(rows[0].note,'Laptop');
 assert.deepEqual(speakerRows({outputs,chosen:'b'}).filter(r=>r.checked).map(r=>r.id),['b']);
 assert.match(speakerRows({outputs,chosen:'gone'})[0].note,/until the chosen speaker is back/);
 assert.deepEqual(speakerRows({outputs:[{id:'ios',name:'iPhone'}]}).map(r=>r.id),['ios','ios']);
});
test('audio buttons: the fill is the real state; pending names the state it is heading to',async()=>{
 const {onAirStatus,micStatus,speakerStatus}=await import('../shared/device-state.mjs');
 const base={session:{state:'authorized',privileges:['on_air']},consent:{speaker:true,microphone:true,broadcast:false},live:{microphone:false,muted:false},handler:{audio:{}},configuration:{policies:{microphone:'always'}}};
 const at=(patch)=>({...base,...patch,handler:{audio:{...(patch.audio||{})}}});
 const pick=s=>[s.look,s.pending];
 assert.deepEqual(pick(speakerStatus(at({unavailable_capabilities:{speaker:'This Device cannot play sound.'}}))),['disabled',false]);
 // Speaker: disabled (Don't), closed (muted), open (red); approval pending heads to open.
 assert.deepEqual(pick(speakerStatus(at({consent:{...base.consent,speaker:false},configuration:{policies:{speaker:'no'}}}))),['disabled',false]);
 assert.deepEqual(pick(speakerStatus(at({consent:{...base.consent,speaker:false},configuration:{policies:{speaker:'ask'}}}))),['closed','open']);
 assert.equal(speakerStatus(at({consent:{...base.consent,speaker:false},configuration:{policies:{speaker:'ask'}}})).muted,true);
 assert.deepEqual(pick(speakerStatus(at({consent:{...base.consent,speaker:false},live:{muted:true},configuration:{policies:{speaker:'ask'}}}))),['closed',false]);
 assert.deepEqual(pick(speakerStatus(at({live:{muted:true}}))),['closed',false]);
 assert.deepEqual(pick(speakerStatus({...at({}),audio:{offers:[{device:'P'}]}})),['open',false]);
 // The only Device on air has no offer to follow but plays its own broadcast: open, and a press mutes it.
 const alone=(state,policy='always')=>speakerStatus({...at({audio:{speaker:{state}}}),configuration:{policies:{speaker:policy}},audio:{offers:[]}});
 assert.deepEqual(pick(alone('running')),['open',false]);assert.notEqual(alone('running').idle,true);
 assert.deepEqual(pick(alone('running','ask')),['open',false]);
 assert.deepEqual(pick(alone('ready')),['closed',false],'the engine waits, nothing plays');assert.equal(alone('ready').idle,true);
 // On Always with nobody on air it is off by itself; a press turns it on.
 assert.deepEqual(pick(speakerStatus(at({}))),['closed',false]);
 assert.equal(speakerStatus(at({})).idle,true);
 assert.notEqual(speakerStatus({...at({}),configuration:{policies:{speaker:'ask'}}}).idle,true);
 // Nobody on air is no activity: grey, whatever the policy.
 assert.deepEqual(pick(speakerStatus({...at({}),configuration:{policies:{speaker:'ask'}}})),['closed',false]);
 assert.deepEqual(pick(speakerStatus({...at({configuration:{revocation_pending:['speaker']}}),audio:{offers:[{device:'P'}]}})),['open','disabled']);
 assert.deepEqual(pick(speakerStatus(at({audio:{speaker:{state:'unsupported',error:'Playback is not available on this Device yet.'}}}))),['disabled',false]);
 // Microphone: disabled (Don't), closed, starting heads to open, recording open, switching off heads to closed.
 assert.deepEqual(pick(micStatus(at({configuration:{policies:{microphone:'no'}}}))),['disabled',false]);
 assert.deepEqual(pick(micStatus(at({}))),['closed',false]);
 assert.deepEqual(pick(micStatus(at({live:{microphone:true},audio:{microphone:{state:'starting'}}}))),['closed','open']);
 assert.deepEqual(pick(micStatus(at({live:{microphone:true},audio:{microphone:{state:'running'}}}))),['open',false]);
 assert.deepEqual(pick(micStatus(at({audio:{microphone:{state:'running'}}}))),['open','closed']);
 assert.deepEqual(pick(micStatus(at({live:{microphone:true},audio:{microphone:{state:'running'}},configuration:{policies:{microphone:'no'}}}))),['open','disabled']);
 // ON AIR: disabled (unavailable), OFF AIR closed, waiting heads to open, ON AIR open, stopping heads to closed.
 assert.deepEqual(pick(onAirStatus(at({unavailable_capabilities:{broadcast:'Needs iOS 27'}}))),['disabled',false]);
 const off=onAirStatus(at({}));assert.deepEqual(pick(off),['closed',false]);assert.equal(off.text,'OFF AIR');
 const asking=onAirStatus(at({consent:{...base.consent,broadcast:true},session:{state:'authorized',privileges:[]}}));
 assert.deepEqual(pick(asking),['closed','open']);assert.equal(asking.text,'WAITING…');
 const syncing=onAirStatus(at({consent:{...base.consent,broadcast:true},audio:{broadcast:{state:'waiting_for_clock'}}}));
 assert.deepEqual(pick(syncing),['closed','open']);assert.equal(syncing.text,'SYNCING…');
 const on=onAirStatus(at({consent:{...base.consent,broadcast:true},audio:{broadcast:{state:'running'}}}));
 assert.deepEqual(pick(on),['open',false]);assert.equal(on.text,'ON AIR');
 assert.deepEqual(pick(onAirStatus(at({audio:{broadcast:{state:'running'}}}))),['open','closed']);
});
test('own Ask requests are listed for this Device user',async()=>{
 const {consentRequests}=await import('../shared/device-state.mjs');
 const r=consentRequests({configuration:{requests:[{key:'speaker',from:'local'},{key:'calibrate_speaker',from:'PEER'},{key:'unknown',from:'x'}]}});
 assert.deepEqual(r.map(x=>[x.key,x.local]),[['speaker',true],['calibrate_speaker',false]]);
 assert.match(r[1].text,/audible calibration sweeps/);
 const [v]=consentRequests({configuration:{requests:[{key:'calibration_volume',from:'PEER',volume:50}]}});
 assert.ok(v.info);assert.match(v.text,/50% volume/);
});

test('playback controls require a supported live broadcast',async()=>{
 const {playbackSource}=await import('../shared/device-state.mjs');
 const snap={device:'me',session:{state:'authorized',privileges:['on_air']},
  handler:{audio:{broadcast:{state:'running'}}},consent:{broadcast:true}};
 assert.equal(playbackSource(snap,'me'),null);
 snap.local_playback='live';
 assert.deepEqual(playbackSource(snap,'me'),{device:'me',incarnation:'live'});
 snap.handler.audio.broadcast.state='disabled';
 assert.equal(playbackSource(snap,'me'),null);
 const source={device:'other',source_key:'default-output',incarnation:'remote',paused:false};
 snap.audio={offers:[source]};
 assert.equal(playbackSource(snap,'other'),null);
 snap.devices=[{id:'other',playback_control:'ask'}];
 assert.deepEqual(playbackSource(snap,'other'),{device:'other',incarnation:'remote',ask:true});
 source.paused=true;
 assert.equal(playbackSource(snap,'other'),null);
});

test('a Device lists its own errors until they are over',async()=>{
 const {deviceErrors}=await import('../shared/device-state.mjs');
 const line=(id,sender,level,text,topic)=>({id,sender,level,text,topic});
 const s={device:'me',handler:{audio:{microphone:{state:'error',error:'access denied'},broadcast:{state:'waiting_for_privilege',error:'x'},speaker:{state:'running'}}},
  messages:[line('1','me','error','Calibration failed. A','calibration'),line('2','other','error','Calibration failed. B','calibration'),
   line('3','me','error','missed the calibration','calibration'),line('4','me','info','volume is 50%','calibration')]};
 assert.deepEqual(deviceErrors(s).map(x=>x.text),['Microphone: access denied','Missed the calibration']);
 s.handler.audio.microphone={state:'running'};
 s.messages.push(line('5','me','info','finished Session calibration.','calibration'));
 assert.deepEqual(deviceErrors(s),[]);
});

test('a beamaudio: link in a message is an invitation until it is answered',async()=>{
 const {sessionInvitations}=await import('../shared/device-state.mjs');
 const now=10000,at=(sender,text,time=now-10,level)=>({sender,text,time,level});
 const live=(...messages)=>[{device:'me',session:{session:'A',name:'Home'},messages}],
  texts=(snapshots,saved,dismissed)=>sessionInvitations(snapshots,saved,dismissed,now).map(i=>i.text);
 const link='beamaudio://s/NEW',invite=at('other',`invites you to Party: ${link}`);
 assert.deepEqual(sessionInvitations(live(invite),{},new Map(),now),[{link,time:now-10,from:'other',via:'Home',text:'invites you to Party'}]);
 assert.deepEqual(texts(live(at('other',`come here (${link}).`))),['invites you to a Session'],'any message with a link counts');
 assert.deepEqual(texts(live(at('me',`x ${link}`),at('other','hello'),at('other',link,now-4000),at('other',link,now-10,'info'))),[]);
 assert.equal(texts([...live(invite),...live({...invite,time:now-9})]).length,1,'one per link');
 // In that Session, or in it since: nothing to join. Left before it was sent: offered by its saved name.
 assert.deepEqual(texts(live(invite),{A:{link}}),[]);
 assert.deepEqual(texts(live(invite),{B:{link,last:now-5}}),[]);
 assert.deepEqual(texts(live(invite),{B:{link,last:now-500,name:'Old'}}),['invites you to Old']);
 assert.deepEqual(texts(live(invite),{},new Map([[link,now-10]])),[]);
 assert.equal(texts(live(invite),{},new Map([[link,now-300]])).length,1,'a later invitation shows again');
});

test('ON AIR speaks for every Session that is on',async()=>{
 const {onAirAll,onAirStatus}=await import('../shared/device-state.mjs');
 const row=(name,broadcast,state,privileges=['on_air'])=>({name,air:onAirStatus({session:{state:'authorized',privileges},consent:{broadcast},handler:{audio:{broadcast:{state}}}})});
 let air=onAirAll([row('PCS',true,'waiting_for_privilege',[]),row('ThinkPad',true,'running')]);
 assert.deepEqual([air.text,air.wanted,air.title],['ON AIR',true,'On air in ThinkPad · Waiting in PCS · Go off air']);
 air=onAirAll([row('PCS',false,'disabled'),row('ThinkPad',false,'disabled')]);
 assert.deepEqual([air.text,air.wanted,air.title],['OFF AIR',false,'Go on air in PCS, ThinkPad']);
 air=onAirAll([row('PCS',false,'disabled'),row('ThinkPad',true,'waiting_for_privilege',[])]);
 assert.deepEqual([air.text,air.wanted],['WAITING…',true]);
});
