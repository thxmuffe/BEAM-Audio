import {invitationIn} from './clipboard-invitation.mjs';
export const escapeHTML = value => String(value ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
export const isActive = s => !!s?.session?.state && s.session.state !== 'idle';
// There are no roles: a Device holds privileges (grant, on_air, ban).
export const has = (s,privilege) => (s?.session?.privileges||[]).includes(privilege);
export const canGrant = s => has(s,'grant');
export const canBan = s => has(s,'ban');
export function deviceName(s, id) { return s.devices?.find(d=>d.id===id)?.name || (id === s.device ? s.device_name || s.managed?.name || 'You' : '') || String(id).slice(0,12); }
export function ownerName(s) {
 const id=s.session?.owner||s.connection?.owner;
 return (id && s.devices?.find(d=>d.id===id)?.name) || s.connection?.owner_name || (id ? deviceName(s,id) : 'the hosting Device');
}
export function capabilityStatus(s,key) { if((s.configuration?.revocation_pending||[]).includes(key))return 'Stopping · confirmation pending'; if(s.unavailable_capabilities?.[key])return s.unavailable_capabilities[key]; const row=s.handler?.audio?.[key]; if(row?.state==='waiting_for_privilege')return 'Waiting for approval'; return row?.error || (row?.state ? ({disabled:'Off',waiting:'Waiting for readiness',starting:'Starting…',running:'Running'}[row.state] || row.state.replaceAll('_',' ')) : s.consent?.[key] ? 'Enabled · waiting for a Session' : 'Off'); }
// always is the standing grant; ask (the default) and no both leave it off.
const CALIBRATION_KEYS=['calibrate_microphone','calibrate_speaker'];
export const policyKeys=key=>key==='calibration'?CALIBRATION_KEYS:[key];
export function policyOf(s,key) {
 if(key==='calibration'){
  const [mic,speaker]=policyKeys(key).map(k=>policyOf(s,k));
  return mic===speaker?mic:'mixed';
 }
 return s.configuration?.policies?.[key] || (s.consent?.[key] ? 'always' : 'ask');
}
export function policyStatus(s,key) {
 const pending=s.configuration?.revocation_pending||[];
 if(policyKeys(key).some(k=>pending.includes(k)))return 'Stopping · confirmation pending';
 const value=policyOf(s,key);
 if(key==='inspect')return {always:'Inspection requests approved automatically',ask:'You approve each inspection request',no:'Inspection requests refused'}[value];
 if(key==='calibration')return {always:'Requests approved automatically',ask:'You approve each request',no:'Requests refused',mixed:'Microphone and speaker choices differ'}[value];
 if(key==='playback_control')return s.unavailable_capabilities?.playback_control||{always:'Track changes are made at once',ask:'You approve each Device once',no:'Requests refused'}[value];
 if(key==='config_requests')return {always:'Changes are made at once',ask:'You approve each change',no:'Requests refused'}[value];
 if(key==='on_air_requests'||key==='rights_requests')return !canGrant(s)?'Applies when you can give rights':{always:'Granted at once',ask:'You answer each request',no:'Ignored'}[value];
 // Nothing asks for these yet; the choice is kept for when something does.
 if(key==='location'||key==='dsp')return 'Not used yet';
 if(value==='always')return capabilityStatus(s,key);
 return 'Off';
}
// Every audio button (mic, speaker, ON AIR) shows its real state as its look:
// disabled (greyed: Settings or hardware rule it out), closed (grey) or
// open (red: really happening). A Device's controls are asynchronous: while it
// is heading somewhere else, pending names the state it is trying to reach
// ('open', 'closed' or 'disabled') and only the outer edge blinks, in that
// state's colour. Pressing a button never disables it; only Settings can.
const control=(look,pending,title,extra={})=>({look,pending:pending&&pending!==look?pending:false,title,...extra});
// A Settings change that turns something off waits for confirmation first.
const stopping=(s,key)=>(s.configuration?.revocation_pending||[]).includes(key);
export const audioControl=(s,key)=>s.handler?.audio_controls?.current?.[key];
export function audioWanted(s,key,fallback) {
 const request=audioControl(s,key);
 return request?.state==='pending'?request.desired:fallback;
}
// ON AIR is open only while capture is really running.
export function playbackSource(s,id) {
 if(!id||s.session?.state!=='authorized')return null;
 if(id===s.device)return s.local_playback&&onAirStatus(s).look==='open'
  ?{device:id,incarnation:s.local_playback}:null;
 const offer=s.devices?.find(d=>d.id===id)?.playback_control;
 if(!offer)return null;
 const output=s.audio?.offers?.find(o=>o.device===id&&o.source_key==='default-output'&&!o.paused&&o.incarnation);
 return output?{device:id,incarnation:output.incarnation,ask:offer==='ask'}:null;
}

export function onAirStatus(s) {
 const request=audioControl(s,'broadcast');
 const wanted=audioWanted(s,'broadcast',!!s.consent?.broadcast),row=s.handler?.audio?.broadcast||{},allowed=has(s,'on_air'),active=isActive(s);
 const unavailable=s.unavailable_capabilities?.broadcast,running=row.state==='running';
 const air=(look,pending,label,title,text=look==='open'?'ON AIR':'OFF AIR')=>
  control(look,pending,title,{wanted,label,text});
 if(unavailable)return air('disabled',false,'Unavailable',unavailable);
 if(request?.state==='failed')return air(running?'open':'closed',false,'On-air problem',request.error);
 if(row.error&&row.state!=='waiting_for_privilege')return air('disabled',false,'On-air problem',row.error);
 if(!wanted)return running?air('open','closed','Going off air…','Going off air','STOPPING…')
  :air('closed',false,'Off air',!active||allowed?'Go on air':'Request to go on air');
 if(running)return air('open',false,'On air','On air · Go off air');
 if(active&&!allowed||row.state==='waiting_for_privilege')return air('closed','open','Waiting for approval','Asked to go on air · Go off air','WAITING…');
 // Audio starts only once the Session clock is synchronised.
 if(row.state==='waiting_for_clock')return air('closed','open','Waiting for the Session clock','Waiting for the Session clock · Go off air','SYNCING…');
 return air('closed','open',active?'Going on air…':'On air when in a Session','Go off air',active?'STARTING…':'OFF AIR');
}
// ON AIR covers every Session that is on: on once any is, else what the first one (the
// selected) or one still waiting says. Each row: {name, air} from onAirStatus.
export function onAirAll(rows) {
 const open=rows.filter(r=>r.air.look==='open'),waiting=rows.filter(r=>r.air.wanted&&r.air.look!=='open'),first=rows[0].air;
 if(rows.length<2)return first;
 const names=list=>list.map(r=>r.name).join(', '),shown=(open[0]||waiting[0]||rows[0]).air;
 return {...shown,wanted:rows.some(r=>r.air.wanted),
  title:open.length?`On air in ${names(open)}${waiting.length?` · Waiting in ${names(waiting)}`:''} · Go off air`
   :waiting.length?`${shown.title} (${names(waiting)})`:first.label==='Off air'?`Go on air in ${names(rows)}`:first.title};
}
// What this Device is doing in the Session, and whether anyone is sending sound.
// The mic: open while really recording; the struck-through icon shows closed.
export function micStatus(s) {
 const live=audioWanted(s,'microphone',!!s.live?.microphone),row=s.handler?.audio?.microphone||{},auto=!!s.configuration?.auto_accept;
 const refused=policyOf(s,'microphone')==='no'&&!auto,unavailable=s.unavailable_capabilities?.microphone;
 const running=row.state==='running',now=running?'open':'closed';
 if(unavailable)return control('disabled',false,unavailable);
 if(audioControl(s,'microphone')?.state==='failed')return control(now,false,audioControl(s,'microphone').error);
 if(row.error)return control('disabled',false,row.error);
 if(refused||stopping(s,'microphone'))return running?control('open','disabled','Microphone is being turned off by Settings')
  :control('disabled',false,'Microphone is set to Don\'t in Settings');
 if(!live)return control(now,'closed','Microphone off · turn on to send it to the Session');
 if(running)return control('open',false,'Microphone on air · turn off');
 if(!s.consent?.microphone)return control('closed','open','Waiting for your approval in Notifications (or set Microphone to Always)');
 return control('closed','open',isActive(s)?'Microphone starting…':'Microphone on when in a Session');
}
// The speaker: open while it plays Session audio (green: this Device gets it), closed
// when muted or not yet approved, disabled when Settings or hardware rule it out.
// On Always it follows the Session: off while there is nothing to play. A Device
// on air alone has no offer from another, but its speaker runs: it plays its own broadcast.
// Pressing the button takes it over (its choice becomes Ask).
export function speakerStatus(s) {
 const row=s.handler?.audio?.speaker||{},muted=!!s.live?.muted,consent=!!s.consent?.speaker;
 const sound=!!(s.audio?.offers||[]).length||row.state==='running';
 const unavailable=s.unavailable_capabilities?.speaker;
 if(unavailable)return control('disabled',false,unavailable,{muted:true,blocked:true});
 const request=audioControl(s,'speaker');
 if(request?.state==='pending'){
  const confirmed=['ready','running'].includes(row.state);
  return control(confirmed?'open':'closed',request.desired?'open':'closed',
   request.desired?'Unmuting speaker…':'Muting speaker…',{muted:!confirmed});
 }
 if(request?.state==='failed')return control(['ready','running'].includes(row.state)?'open':'closed',false,request.error,{muted});
 const refused=policyOf(s,'speaker')==='no'&&!s.configuration?.auto_accept;
 if(row.error)return control('disabled',false,row.error,{muted:true,blocked:true});
 if(consent&&stopping(s,'speaker'))return control(muted?'closed':'open','disabled','Speaker is being turned off by Settings',{muted});
 if(!consent){
  if(refused)return control('disabled',false,'Speaker is set to Don\'t in Settings',{muted:true,blocked:true,refused:true});
  // Choose: closed until this Device's user allows it in Requests.
  if(muted)return control('closed',false,'Muted · unmute (asks for approval)',{muted:true});
  return control('closed','open','Waiting for your approval in Notifications (or set Speaker to Always)',{muted:true});
 }
 if(muted)return control('closed',false,'Muted · unmute',{muted:true});
 if(policyOf(s,'speaker')==='always'&&!sound)
  return control('closed',false,'Speaker plays by itself when a Device goes on air',{muted:false,idle:true});
 if(!sound)return control('closed',false,'Speaker on · nobody is on air · mute',{muted:false});
 return control('open',false,'Speaker on · mute',{muted:false});
}
export function deviceStatus(s,online=true) {
 if(!online)return 'Device unavailable';
 if(s.connection?.state==='rejoining')return 'Rejoining';
 const state=s.session?.state;
 return ({authorized:'Connected',waiting:'Joining',discovering:'Joining',ended:'Banned',ending:'Leaving',idle:'No session'})[state]||(state?String(state).replaceAll('_',' '):'No session');
}
const SESSION_ACTIVITY = new Map([['empty','Empty'],['quiet','Quiet'],['on_air','On air']]);
export function sessionStatus(s) {
 if(!isActive(s))return 'No Session';
 return SESSION_ACTIVITY.get(s.session.activity)||'';
}
export function acceptedSend(reply) { return !reply.error || reply.error==='some_recipients_unavailable'; }

export const canEditSession = s => has(s,'grant') || has(s,'on_air');

// Completes "<Device> …", as the core's chat lines do.
export const REQUEST_TEXT = {on_air:'asks to go on air',grant:'asks for the right to give and take rights',ban:'asks for the right to ban Devices'};
// Ask requests for this Device's own uses (configuration.requests), answered by
// its user: Allow turns the use on. From 'local' means this Device itself.
const CONSENT_TEXT = {
 inspect:{local:'Approve inspecting this Device and downloading diagnostic logs?',device:'asks to inspect this Device and download diagnostic logs'},
 microphone:{local:'Approve recording with this Device\'s microphone?',device:'asks to use your microphone'},
 calibrate_speaker:{local:'Allow audible calibration sweeps on this Device?',device:'asks to play audible calibration sweeps on your speakers'},
 calibrate_microphone:{local:'Allow local microphone recording during calibration?',device:'asks to record your microphone locally throughout Session calibration'},
 speaker:{local:'Approve playing Session sound?',device:'asks to play sound on your speaker'},
 dsp:{local:'Approve audio processing?',device:'asks to process your audio'}};
export function consentRequests(s) {
 return (s.configuration?.requests||[]).filter(r=>r.key in CONSENT_TEXT||r.key==='playback_control'||r.key==='config_requests'||r.key==='calibration_volume').map(r=>r.key==='calibration_volume'?{
  // Nothing to answer: it goes away once the volume is there.
  info:true,key:r.key,from:r.from,text:`asks for ${r.volume}% volume. If it does not change by itself, set it with the volume buttons.`
 }:({
  consent:true,key:r.key,from:r.from,local:r.from==='local',
  ...(r.id?{id:r.id}:{}),
  text:r.key==='config_requests'?'asks you to '+r.wants:r.key==='playback_control'?(r.direction==='playpause'?'asks to play or pause Music':'requests the '+(r.direction==='previous'?'previous':'next')+' track in Music'):
   CONSENT_TEXT[r.key][r.from==='local'?'local':'device']}));
}
// The rows of the speaker list. The first output is the one in use.
export function speakerRows({outputs=[],chosen=''}) {
 const kind=o=>o.bluetooth?'bluetooth':o.hdmi?'hdmi':o.onboard?'onboard':'speaker';
 if(outputs[0]?.id==='ios')return [{id:'ios',name:outputs[0].name,kind:kind(outputs[0]),checked:true},{id:'ios',name:'Other speakers…',kind:'system'}];
 const known=outputs.filter(o=>o.id),missing=chosen&&!known.some(o=>o.id===chosen);
 return [{id:'',name:'Same as the system',kind:'system',checked:!chosen,note:missing?'Used until the chosen speaker is back':!chosen&&known.length?known[0].name:''},
  ...known.map(o=>({id:o.id,name:o.name,kind:kind(o),checked:o.id===chosen}))];
}
// What is wrong on this Device, for its own notifications: audio that failed
// (gone once it works), then the newest error of each kind from Chat, until
// dismissed or, for a calibration, until one finishes here.
export function deviceErrors(s) {
 const live=Object.entries(s.handler?.audio||{}).filter(([,row])=>row?.error&&!['waiting_for_privilege','unsupported'].includes(row.state))
  .map(([key,row])=>({key:'audio-'+key,text:`${({microphone:'Microphone',speaker:'Speaker',broadcast:'On air'})[key]||key}: ${row.error}`}));
 const newest=new Map();
 for(const m of s.messages||[]){
  if(m.sender!==s.device)continue;
  if(m.level==='error')newest.set(m.topic||'system',{key:m.id,text:m.text[0].toUpperCase()+m.text.slice(1),dismiss:true});
  else if(m.topic==='calibration'&&m.text.startsWith('finished '))newest.delete('calibration');
 }
 return [...live,...newest.values()];
}
// A chat message with a beamaudio: link is an invitation, for an hour, unless this
// Device is in that Session or took part after it was sent. The newest per link.
// snapshots: the live Sessions; dismissed: link -> time of the answered one (s).
export function sessionInvitations(snapshots,saved={},dismissed=new Map(),now=Date.now()/1000) {
 const found=new Map(),joined=new Set(snapshots.map(s=>s.session?.session));
 const known=new Map(Object.entries(saved||{}).filter(([,s])=>s.link).map(([sid,s])=>[s.link,{sid,...s}]));
 for(const s of snapshots)for(const m of s.messages||[]){
  if(m.sender===s.device||['info','debug','error'].includes(m.level)||!(m.time>now-3600))continue;
  const link=invitationIn(m.text),own=known.get(link);
  // Copies sent to several Sessions can differ by a few seconds.
  if(!link||joined.has(own?.sid)||own?.last>=m.time||dismissed.get(link)+5>=m.time||found.get(link)?.time>=m.time)continue;
  const named=/^invites you to (.{1,80}): beamaudio:/i.exec(m.text)?.[1];
  found.set(link,{link,time:m.time,from:m.sender,via:s.session?.name||'Session',text:`invites you to ${own?.name||named||'a Session'}`});
 }
 return [...found.values()].sort((a,b)=>b.time-a.time);
}
// Requests this Device can answer: only a grant holder sees them, and only from Devices still here.
export function openRequests(s) {
 if(!canGrant(s))return [];
 return (s.devices||[]).filter(d=>!d.local&&d.id!==s.device&&['authorized','ok'].includes(d.state)).flatMap(d=>(d.requests||[]).filter(p=>p in REQUEST_TEXT&&!(d.privileges||[]).includes(p)).map(privilege=>({device:d.id,privilege,text:REQUEST_TEXT[privilege]})));
}
