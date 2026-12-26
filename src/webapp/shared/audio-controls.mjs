import {$,why,first,NO_SESSION,OFFLINE,BUSY} from './controls.mjs';
import {escapeHTML as e,has,onAirAll,onAirStatus,micStatus,speakerStatus,speakerRows,audioWanted} from './device-state.mjs';
import {session} from './store.mjs';
import {joinedSessions} from './session-list.mjs';

export function installAudioControls({selection,otherSessions,pending,command,run,request,schedule,fail,openDialog}){
 const submittedAudio=new Map(),directions=new Map();
 async function changeAudio(control,enabled,key){
  if(directions.has(key))return;
  directions.set(key,enabled?'open':'closed');
  if(key==='broadcast')showSubmission();
  try{return await submitAudio(control,enabled,key);}
  finally{directions.delete(key);schedule('air');}
 }
 async function submitAudio(control,enabled,key){
  const {current:slot,adapter}=selection();
  if(adapter){
   if(control==='broadcast')return command('capability',{capability:control,enabled},key,slot);
   if(control==='microphone')return command('microphone_live',{enabled},key,slot);
   return command('speaker_mute',{muted:!enabled},key,slot);
  }
  const reply=await command('audio_control',{control,enabled},key,slot);
  if(reply?.result){
   const requests=submittedAudio.get(slot)||new Map();
   requests.set(control,reply.result);
   submittedAudio.set(slot,requests);schedule('air');
  }
  return reply;
 }

 function audioState(){
  const {state,current}=selection();
  for(const slot of submittedAudio.keys())if(!session(slot)?.joined)submittedAudio.delete(slot);
  const requests=submittedAudio.get(current);
  if(!requests)return state;
  const controls=state.handler?.audio_controls||{},latest={...controls.current};
  for(const [control,request] of requests){
   const observed=latest[control]?.request_id===request.request_id?latest[control]
    :controls.history?.find(item=>item.request_id===request.request_id);
   if(!observed)latest[control]=request;
   else if(observed.state!=='pending'){
    requests.delete(control);
    if(observed.state==='failed')fail(observed.error||'The audio control failed.');
   }
  }
  if(!requests.size)submittedAudio.delete(current);
  return {...state,handler:{...state.handler,audio_controls:{...controls,current:latest}}};
 }

 // Wanting to be on air asks each Session that has not given the right, once.
 const askedOnAir=new Set();
 function askToGoOnAir(online){
  for(const {id,snapshot:s} of joinedSessions()){
   if(!s?.consent?.broadcast)askedOnAir.delete(id);
   else if(online&&!pending.has('leave-'+id)&&s.session?.state==='authorized'&&!has(s,'on_air')&&!askedOnAir.has(id)){askedOnAir.add(id);void run('request_privilege',{privilege:'on_air'},'request_privilege-'+id,id);}
  }
 }
 // The bridge may take a while to acknowledge a press. Keep its direction
 // across redraws, even if a capture update arrives before the reply.
 function showSubmission(){
  const submittingAir=directions.get('broadcast')==='open';
  const b=$('on-air');
  b.textContent=submittingAir?'STARTING…':'STOPPING…';
  b.dataset.pending=submittingAir?'open':'closed';
  b.setAttribute('aria-busy','true');
  why(b,submittingAir?'Starting audio sharing…':'Stopping audio sharing…');
 }
 function renderControls(){
  const {state,current,online}=selection();
  const observed=audioState();
  const leaving=id=>pending.has('leave-'+id);
  const others=otherSessions().filter(s=>!leaving(s.id));
  const closing=leaving(current)&&!others.length;
  const rows=others.map(s=>({name:s.snapshot.session.name||s.name,air:onAirStatus(s.snapshot)}));
  if(!leaving(current)||closing)rows.unshift({name:session(current)?.name||'',air:onAirStatus(observed)});
  const source=leaving(current)&&others.length?others[0].snapshot:observed;
  const air=onAirAll(rows),mic=micStatus(source),spk=speakerStatus(source),here=!!session(current);
  // The fill is the real state (data-look: disabled, closed, open); data-pending
  // names the state it is trying to reach, blinking the edge in that state's colour.
  const usable=here&&online;
  const show=(el,status,key)=>{
   const look=usable?status.look:'disabled';
   // Consent can stay enabled while the last Session releases its audio.
   const wasOpen=look==='open'||el.dataset.look==='open'||el.dataset.pending==='closed';
   const toward=closing?(wasOpen?'closed':false):directions.get(key)||status.pending;
   el.dataset.look=look;
   el.dataset.pending=usable&&toward?toward:'false';
   el.setAttribute('aria-busy',String(!!(usable&&toward)));
   if(usable&&toward&&key!=='broadcast')el.title=(toward==='open'?'Starting ':'Stopping ')+(key==='mic'?'microphone…':'speaker…');
  };
  const b=$('on-air');
  b.setAttribute('aria-pressed',String(air.wanted));
  askToGoOnAir(online);
  show(b,air,'broadcast');
  if(closing){
   b.textContent=b.dataset.pending==='closed'?'STOPPING…':'OFF AIR';
   why(b,'Leaving Session…');
  }else if(directions.has('broadcast'))showSubmission();
  else{
   b.textContent=air.text;
   b.setAttribute('aria-busy',String(!!air.pending));
   why(b,first(!here,NO_SESSION,!online,OFFLINE),state.unavailable_capabilities?.broadcast||air.title||'');
  }
  const m=$('mic');m.setAttribute('aria-pressed',String(mic.look==='open'));why(m,first(!here,NO_SESSION,!online,OFFLINE,pending.has('mic'),BUSY),mic.title);show(m,mic,pending.has('mic'));
  const s=$('speaker'),output=observed.handler?.audio?.speaker?.meter?.output_name;
  const speakerTitle=[spk.title,output&&`Output: ${output}`].filter(Boolean).join(' · ');
  s.dataset.muted=String(!!spk.muted);s.setAttribute('aria-pressed',String(!!spk.muted));s.setAttribute('aria-label',spk.muted?'Unmute speaker':'Mute speaker');why(s,first(!here,NO_SESSION,!online,OFFLINE,pending.has('mute'),BUSY),speakerTitle);show(s,spk,pending.has('mute'));
  return {observed,usable};
 }

 // ON AIR, mic and speaker act on every Session that is on; the Device's next state settles them.
 $('on-air').onclick=async()=>{const {state}=selection();const enabled=$('on-air').getAttribute('aria-pressed')!=='true';
  if(enabled&&state.unavailable_capabilities?.broadcast){openDialog('Audio sharing unavailable',`<p>${e(state.unavailable_capabilities.broadcast)}</p>`);return;}
  try{await changeAudio('broadcast',enabled,'broadcast');}
  catch(err){openDialog(enabled?'Could not go on air':'Could not go off air',`<p>${e(err.message)}</p>`);}
 };
 $('mic').onclick=()=>{const {state}=selection();const enabled=!audioWanted(audioState(),'microphone',!!state.live?.microphone);
  if(enabled&&state.unavailable_capabilities?.microphone){openDialog('Microphone unavailable',`<p>${e(state.unavailable_capabilities.microphone)}</p>`);return;}
  changeAudio('microphone',enabled,'mic').catch(err=>fail(err.message));};
 // A long press (or right click) lists the speakers.
 const SPEAKER_ICONS={system:'<path d="M20 11a8 8 0 0 0-14.9-3M4 4v4h4M4 13a8 8 0 0 0 14.9 3M20 20v-4h-4"/>',
  bluetooth:'<path d="m7 7 10 10-5 5V2l5 5L7 17"/>',hdmi:'<rect x="3" y="4" width="18" height="12" rx="2"/><path d="M8 20h8"/>',
  onboard:'<path d="M5 5h14v10H5zM2 19h20"/>',speaker:'<rect x="6" y="2" width="12" height="20" rx="2"/><circle cx="12" cy="14" r="3"/><path d="M12 7h.01"/>'};
 let speakerPress,speakerHeld=false;
 function closeSpeakers(){clearTimeout(speakerRefresh);$('speaker-menu').hidden=true;}
 async function openSpeakers(){$('speaker-menu').innerHTML='<p class="muted">Looking for speakers…</p>';$('speaker-menu').hidden=false;await listSpeakers();}
 // While the list is open it follows speakers that come and go, and the system's default.
 let speakerList='',speakerRefresh;
 async function listSpeakers(){
  const menu=$('speaker-menu'),slot=selection().current;clearTimeout(speakerRefresh);
  try{
   const reply=await request('speakers',{},slot);if(reply.error)throw Error(reply.error);
   if(menu.hidden)return;
   const html='<h2>Speaker</h2>'+speakerRows(reply.result||{}).map(o=>`<button type="button" role="menuitemradio" aria-checked="${!!o.checked}" data-speaker-output="${e(o.id)}">`
    +`<svg viewBox="0 0 24 24" aria-hidden="true">${SPEAKER_ICONS[o.kind]}</svg><span>${e(o.name)}${o.note?`<small>${e(o.note)}</small>`:''}</span></button>`).join('');
   if(html!==speakerList||!menu.querySelector('button')){speakerList=html;menu.innerHTML=html;menu.querySelector('[aria-checked=true]')?.focus();}
   speakerRefresh=setTimeout(listSpeakers,2000);
  }catch(err){menu.innerHTML=`<p class="error-text">${e(err.message)}</p>`;}
 }
 $('speaker').addEventListener('pointerdown',ev=>{speakerHeld=false;clearTimeout(speakerPress);
  if(ev.button===0)speakerPress=setTimeout(()=>{speakerHeld=true;void openSpeakers();},500);});
 for(const name of ['pointerup','pointerleave','pointercancel'])$('speaker').addEventListener(name,()=>clearTimeout(speakerPress));
 $('speaker').addEventListener('contextmenu',ev=>{ev.preventDefault();clearTimeout(speakerPress);if(!speakerHeld){speakerHeld=ev.pointerType==='touch';void openSpeakers();}});
 $('speaker-menu').addEventListener('click',ev=>{const b=ev.target.closest('[data-speaker-output]');if(!b)return;
  closeSpeakers();void run('choose_speaker',{output:b.dataset.speakerOutput});});
 $('speaker-menu').addEventListener('keydown',ev=>{if(ev.key==='Escape'){closeSpeakers();$('speaker').focus();}});
 $('speaker').onclick=()=>{if(speakerHeld){speakerHeld=false;return;}
  const {state}=selection();
  const observed=audioState(),spk=speakerStatus(observed);
  if(spk.refused){openDialog('Speaker use is not approved',`<p>${e(spk.title)}. Change Speaker in Settings to use the speaker.</p>`);return;}
  // Off only because nobody is on air: pressing turns it on, and takes it over.
  const enabled=spk.idle||!audioWanted(observed,'speaker',!state.live?.muted);
  changeAudio('speaker',enabled,'mute').catch(err=>fail(err.message));};
 return {renderControls,closeSpeakers};
}
