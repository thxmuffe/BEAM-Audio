import {$} from './controls.mjs';
import {session,sessionList} from './store.mjs';
import {joinedSessions,suggestSessionName} from './session-list.mjs';
import {sessionEntry} from './session-entry.mjs';
import {invitationIn} from './clipboard-invitation.mjs';

const DEFAULT_RECEPTION='wss://beamaudio.onrender.com/reception';

// Keep the preferred Session while it reconnects, but show a live one if available.
export function pickCurrent(chosen,current){
 const joined=joinedSessions(),available=joined.length?joined:sessionList();
 if(available.some(s=>s.id===chosen))return chosen;
 if(available.some(s=>s.id===current))return current;
 return available[0]?.id||null;
}

export function showSessions(open){$('sessions-panel').hidden=!open;$('sessions-button').setAttribute('aria-expanded',String(open));}

export function installSessionActions({selection,makeCurrent,request,absorb,command,run,
                                       pending,schedule,fail,go}){
 document.body.insertAdjacentHTML('beforeend',`<dialog id="create-session-dialog" aria-labelledby="create-session-title"><form id="create-session-form"><div class="dialog-heading"><h2 id="create-session-title">Create a Session</h2><button type="button" id="close-create-session" aria-label="Close">×</button></div><label class="field" for="create-name">Session name or invitation link</label><input id="create-name" type="text" required maxlength="32768"><label class="field" for="create-reception">Reception URL</label><input id="create-reception" type="url" required><p id="create-error" role="alert"></p><div class="dialog-actions"><button id="submit-create" class="primary" type="submit">Create</button></div></form></dialog>`);
 document.body.insertAdjacentHTML('beforeend',`<dialog id="remote-control-dialog" aria-labelledby="remote-control-title"><form method="dialog"><h2 id="remote-control-title">Allow remote control?</h2><p>This is a remote control Session: whoever manages it can move this device to other Sessions. Joining changes this device's settings to allow that.</p><div class="dialog-actions"><button value="no">Cancel</button><button value="yes" class="primary">Allow and join</button></div></form></dialog>`);
 function approveRemoteControl(){
  const dialog=$('remote-control-dialog');dialog.returnValue='';dialog.showModal();
  return new Promise(done=>{dialog.onclose=()=>done(dialog.returnValue==='yes');});
 }
 // A Session slot that is not joined, other than the current one when it is live; else a new one.
 async function blankSlot(){
  const {current,adapter}=selection(),cur=session(current);
  if(cur&&!cur.joined)return cur.id;
  if(adapter)return 'preview';
  const free=sessionList().find(s=>!s.joined&&s.id!==current);if(free)return free.id;
  const added=await request('new_session',{},null);absorb(added);return added.session_id;
 }
 // Join = make it the active Session (by link). Already live here? Just make it current.
 async function joinLink(text){
  const link=invitationIn(text)??text; // a web page's address may carry the link
  const live=joinedSessions().find(s=>s.snapshot?.session?.session&&s.snapshot.contacts?.sessions?.[s.snapshot.session.session]?.link===link);
  if(live){makeCurrent(live.id);return;}
  const slot=await blankSlot(),join=more=>command('join_session',{invitation:link,...more},'join_session',slot);
  let r;
  try{r=await join();}
  catch(err){
   if(err.message!=='remote_control_refused')throw err;
   if(!await approveRemoteControl())throw Error('Not joined: remote control was not allowed.');
   r=await join({allow_remote_control:true});
  }
  makeCurrent(r?.session_id||slot);
 }

 async function createSession(name,reception=selection().state.default_reception||DEFAULT_RECEPTION){
  const slot=await blankSlot(),made=await request('create_session',{name,receptions:[reception]},slot);absorb(made,slot);
  if(made.error)throw Error(made.error);makeCurrent(made.session_id||slot);
 }
 async function switchOn(sid){
  const link=selection().state.contacts?.sessions?.[sid]?.link,key='join-'+sid;
  if(!link||pending.has(key))return;
  pending.add(key);schedule();
  try{await joinLink(link);}finally{pending.delete(key);schedule();}
 }
 $('sessions-button').onclick=()=>showSessions($('sessions-panel').hidden);

 // Create: the dialog is the confirmation. Nothing changes until Create; then the new Session is current.
 let createAfter=null;
 function updateSessionEntry(){
  const joining=sessionEntry($('create-name').value).method==='join_session';
  $('submit-create').textContent=joining?'Join':'Create';
  $('create-session-title').textContent=joining?'Join a Session':'Create a Session';
  $('create-reception').disabled=joining;$('create-reception').hidden=joining;
  document.querySelector('label[for="create-reception"]').hidden=joining;
 }
 $('create-name').addEventListener('input',updateSessionEntry);
 // One tap (or a fresh install) makes and switches on a Session with the suggested name.
 async function createSuggested(){
  if(pending.has('create'))return;
  pending.add('create');schedule();
  try{await createSession(newSessionName());}finally{pending.delete('create');schedule();}
 }
 function newSessionName(){const {state,config}=selection();return suggestSessionName(state,config?.device_name);}
 function openCreate(after){
  createAfter=after||null;$('create-error').textContent='';$('create-name').value=newSessionName();updateSessionEntry();
  if(!$('create-reception').value)$('create-reception').value=selection().state.default_reception||DEFAULT_RECEPTION;
  $('create-session-dialog').showModal();$('create-name').select();
 }
 $('close-create-session').onclick=()=>$('create-session-dialog').close();
 $('create-session-form').onsubmit=async ev=>{
  ev.preventDefault();if(pending.has('create'))return;pending.add('create');$('submit-create').disabled=true;$('create-error').textContent='';
  try{const entry=sessionEntry($('create-name').value);
   if(entry.method==='join_session')await joinLink(entry.invitation);
   else await createSession(entry.name,$('create-reception').value.trim());
   $('create-session-dialog').close();if(createAfter)go(createAfter);
  }catch(err){$('create-error').textContent=err.message;}
  finally{pending.delete('create');$('submit-create').disabled=false;}
 };

 function handleSessionClick(ev,b,closeMenu){
  if(b.dataset.current){closeMenu();showSessions(false);makeCurrent(b.dataset.current);return true;}
  if(b.dataset.leaveSwitch){ev.preventDefault();const id=b.dataset.leaveSwitch;run('leave_session',{},'leave-'+id,id);return true;}
  if(b.hasAttribute('data-create-switch')){ev.preventDefault();createSuggested().catch(err=>fail(err.message));return true;}
  if(b.dataset.joinSwitch){ev.preventDefault();switchOn(b.dataset.joinSwitch).catch(err=>fail(err.message));return true;}
  if(b.hasAttribute('data-new-session')){showSessions(false);openCreate();return true;}
  return false;
 }
 return {openCreate,joinLink,createSuggested,handleSessionClick};
}
