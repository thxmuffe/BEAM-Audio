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
