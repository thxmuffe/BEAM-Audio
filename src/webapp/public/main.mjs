import {$,setText} from './controls.mjs';
import {openDevice,sendCommand,listen} from './browser.mjs';
import {session,sessionList,setSessions,applySnapshot,applyChat} from './store.mjs';
import {deviceStatus,acceptedSend} from './device-state.mjs';
import {joinedSessions,renderSessionLists} from './session-list.mjs';
import {installSessionActions,pickCurrent,showSessions} from './session-actions.mjs';
import {installNavigation} from './navigation.mjs';
import {installAudioControls} from './audio-controls.mjs';
import {installRequests} from './requests.mjs';
import {installShare} from './share.mjs';

let config,current,chosen,online=false,page='home',state={},scheduled=false;
const pending=new Set();
const selection=()=>({current,state,online,config});
const otherSessions=()=>joinedSessions().filter(s=>s.id!==current&&s.snapshot?.session?.state==='authorized');
function fail(message){setText($('error'),message);}
function schedule(){
 if(scheduled)return;
 scheduled=true;
 requestAnimationFrame(render);
}
function makeCurrent(id){
 if(current!==id)clearAI();
 current=chosen=id;
 resetShare();
 schedule();
}
function request(method,values={},slot=current){
 const body={method,...values,request_id:crypto.randomUUID?.()??Array.from(crypto.getRandomValues(new Uint8Array(16)),b=>b.toString(16).padStart(2,'0')).join('')};
 if(slot)body.session=slot;
 return sendCommand(config.token,body);
}
function absorb(reply,slot){
 if(reply.sessions)setSessions(reply.sessions);
 if(reply.device)applySnapshot(reply.session_id||slot,reply);
 schedule();
}
async function command(method,values={},key=method,slot=current){
 if(pending.has(key))return null;
 pending.add(key);schedule();
 try{
  const reply=await request(method,values,slot);
  absorb(reply,slot);
  if(reply.error&&!(method==='send'&&acceptedSend(reply)))throw Error(reply.error);
  return reply;
 }finally{pending.delete(key);schedule();}
}
function run(...args){return command(...args).catch(err=>fail(err.message));}
function renderPreset(online){
 const configuration=state.configuration||{},preset=configuration.preset;
 for(const button of document.querySelectorAll('[data-home-preset]')){
  const name=button.dataset.homePreset;
  button.setAttribute('aria-pressed',String(preset===name&&(name!=='friendly'||!!configuration.auto_accept)));
  button.disabled=!online||pending.has('preset');
 }
 setText($('home-preset-note'),{
  friendly:'Switch to Strict in larger Sessions.',
  strict:'Switch to Friendly among people you trust.',
  advanced:'You use Custom settings.'
 }[preset]||'');
}

function openDialog(title,html,label,action){
 setText($('title'),title);
 $('body').innerHTML=html;
 setText($('task-error'),'');
 const button=$('confirm');
 button.hidden=!action;
 button.textContent=label||'';
 button.onclick=async()=>{
  button.disabled=true;
  try{await action();$('dialog').close();}
  catch(err){setText($('task-error'),err.message);}
  finally{button.disabled=false;}
 };
 $('dialog').showModal();
}
const {openCreate,joinLink,handleSessionClick}=installSessionActions({
 selection,makeCurrent,request,absorb,command,run,pending,schedule,fail,go:view=>go(view)
});
const {go,renderNavigation}=installNavigation(['home','share'],{
 current:()=>current,makeCurrent,openCreate,select(view){page=view;schedule();}
});
const {renderControls,closeSpeakers}=installAudioControls({
 selection,otherSessions,pending,command,run,request,schedule,fail,openDialog
});
const {renderRequests}=installRequests({selection,pending,schedule,run,fail,joinLink});
const {renderShare,resetShare}=installShare({
 selection,otherSessions,command,pending,schedule,openDialog,onCopy:()=>{},shareTitle:'BEAM Audio invitation'
});
for(const button of document.querySelectorAll('[data-home-preset]'))
 button.onclick=()=>run('preset',{name:button.dataset.homePreset},'preset');
$('home-join').onclick=()=>openCreate();
$('home-air').onclick=()=>$('on-air').click();
document.addEventListener('click',ev=>{
 if(!ev.target.closest('#speaker,#speaker-menu'))closeSpeakers();
 const b=ev.target.closest('button');
 if(b?.dataset.go){go(b.dataset.go);return;}
 if(b)handleSessionClick(ev,b,()=>{});
});
document.addEventListener('keydown',ev=>{
 if(ev.key!=='Escape')return;
 showSessions(false);
 $('requests-panel').hidden=true;
 $('requests-button').setAttribute('aria-expanded','false');
});
function render(){
 scheduled=false;
 const next=pickCurrent(chosen,current);
 if(next!==current){resetShare();clearAI();}
 current=next;
 state=session(current)?.snapshot||{};
 const ready=online&&!!session(current)?.snapshot;
 $('sessions-button').disabled=!ready;
 $('home-join').disabled=!online;
 document.querySelector('[data-view="share"]').disabled=!online;
 renderNavigation(page);
 renderSessionLists({state,current,pending,ready,deviceName:config?.device_name});
 renderPreset(online);
 renderControls();
 renderRequests();
 setText($('device'),state.device_name||'BEAM Audio');
 setText($('status'),[state.session?.name,deviceStatus(state,online)].filter(Boolean).join(' · '));
 setText($('app-version'),state.version?`BEAM Audio ${state.version}`:'');
 if(page==='share')renderShare({state,online,active:!!session(current)?.joined});
}
// Only this form calls the local assistant. Never route a question through send.
let aiTurn=0;
function clearAI(){
 aiTurn++;
 $('ai-input').value='';
 setText($('ai-answer'),'');
 for(const button of $('ai-form').querySelectorAll('button'))button.disabled=false;
}
$('ai-form').onsubmit=async ev=>{
 ev.preventDefault();
 const command=ev.submitter?.value||$('ai-input').value.trim();
 if(!config?.ai||!command)return;
 const turn=++aiTurn,answer=$('ai-answer'),buttons=ev.currentTarget.querySelectorAll('button');
 for(const button of buttons)button.disabled=true;
 setText(answer,/^(?:\/ai +)?login\b/i.test(command)?'Continue in your browser…':'Working…');
 try{
  const response=await fetch('/api/ai',{method:'POST',
   headers:{'Content-Type':'application/json','X-BEAM-Audio-Token':config.token},
   body:JSON.stringify({command,session:current})});
  const result=await response.json();
  if(turn===aiTurn)setText(answer,result.text||result.error||'No answer.');
 }catch{
  if(turn===aiTurn)setText(answer,'The local assistant is unavailable.');
 }finally{
  if(turn===aiTurn)for(const button of buttons)button.disabled=false;
 }
};
function receive(ev){
 if(ev.type==='sessions')setSessions(ev.sessions);
 else if(ev.type==='session')applySnapshot(ev.session_id,ev.snapshot);
 else if(ev.type==='chat')applyChat(ev.session_id,ev.add,ev.remove,ev.reset);
 else return;
 schedule();
}
render();
openDevice().then(device=>{
 config=device;
 $('assistant').hidden=!device.ai;
 return listen(config.token,receive,connected=>{online=connected;schedule();});
}).catch(err=>fail(err.message));
