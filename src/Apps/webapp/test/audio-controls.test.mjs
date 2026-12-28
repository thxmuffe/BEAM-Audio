import test from 'node:test';
import assert from 'node:assert/strict';
import {installAudioControls} from '../shared/audio-controls.mjs';
import {setSessions} from '../shared/store.mjs';

test('a broadcast press shows its direction immediately and through redraws before acknowledgement',async t=>{
 const buttons={};
 globalThis.document={getElementById:id=>buttons[id]??={dataset:{},addEventListener(){},
  setAttribute(k,v){this[k]=v;},getAttribute(k){return this[k];}}};
 t.after(()=>{delete globalThis.document;setSessions([]);});
 setSessions([{id:'s',session:'s'}]);
 const state={session:{state:'authorized',privileges:['on_air']},consent:{broadcast:false},
  handler:{audio:{broadcast:{state:'disabled'}}}};
 let reply;
 const {renderControls}=installAudioControls({selection:()=>({current:'s',state,online:true}),
  otherSessions:()=>[],pending:new Set(),schedule(){},command:()=>new Promise(resolve=>{reply=resolve;})});
 renderControls();
 const b=buttons['on-air'];
 for(const enabled of [true,false]){
  const click=b.onclick();
  const text=enabled?'STARTING…':'STOPPING…';
  assert.equal(b.textContent,text);
  assert.equal(b.disabled,true);
  assert.equal(b.dataset.look,enabled?'closed':'open');
  state.consent.broadcast=enabled;
  state.handler.audio.broadcast.state=enabled?'running':'disabled';
  renderControls();
  assert.equal(b.textContent,text);
  assert.equal(b.dataset.pending,enabled?'open':'closed');
  reply({});await click;renderControls();
  assert.equal(b.textContent,enabled?'ON AIR':'OFF AIR');
  assert.equal(b.disabled,false);
  assert.equal(b['aria-busy'],'false');
 }
});

test('leaving keeps the stopping direction through early audio updates',t=>{
 const buttons={},pending=new Set();
 globalThis.document={getElementById:id=>buttons[id]??={dataset:{},addEventListener(){},setAttribute(k,v){this[k]=v;}}};
 t.after(()=>{delete globalThis.document;setSessions([]);});
 setSessions([{id:'s',session:'s'}]);
 const audio={broadcast:{state:'running'},microphone:{state:'running'},speaker:{state:'running'}};
 const state={session:{state:'authorized',privileges:['on_air']},consent:{broadcast:true,microphone:true,speaker:true},live:{microphone:true},handler:{audio}};
 const others=[];
 const {renderControls}=installAudioControls({selection:()=>({current:'s',state,online:true}),otherSessions:()=>others,pending});
 renderControls();
 pending.add('leave-s');
 renderControls();
 const b=buttons['on-air'];
 assert.equal(b.textContent,'STOPPING…');
 for(const row of Object.values(audio))row.state='disabled';
 renderControls();
 assert.equal(b.textContent,'STOPPING…');
 for(const button of [b,buttons.mic,buttons.speaker])assert.equal(button.dataset.pending,'closed');
 others.push({id:'other',snapshot:{...state,handler:{audio:{broadcast:{state:'running'}}}}});
 renderControls();
 assert.equal(b.textContent,'ON AIR');
});

test('speaker hover hint identifies the active output device',t=>{
 const buttons={};
 globalThis.document={getElementById:id=>buttons[id]??={dataset:{},addEventListener(){},
  setAttribute(k,v){this[k]=v;},getAttribute(k){return this[k];}}};
 t.after(()=>{delete globalThis.document;setSessions([]);});
 setSessions([{id:'speaker',session:'session'}]);
 const state={session:{state:'authorized'},consent:{speaker:true},live:{muted:false},
  handler:{audio:{speaker:{state:'running',meter:{output_name:'USB Speakers'}}}}};
 const {renderControls}=installAudioControls({selection:()=>({current:'speaker',state,online:true}),
  otherSessions:()=>[],pending:new Set(),schedule(){},command(){}});
 renderControls();
 assert.equal(buttons.speaker.title,'Speaker on · mute · Output: USB Speakers');
});
