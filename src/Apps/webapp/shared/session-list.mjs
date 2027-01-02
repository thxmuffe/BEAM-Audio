import {$,BUSY} from './controls.mjs';
import {escapeHTML as e,onAirStatus} from './device-state.mjs';
import {device,nameParts,sessionList} from './store.mjs';
import {patchChildren} from './dom.mjs';

const renderedLists=new WeakMap();
// A Session's own name; until it has said it, the name this Device remembers.
export function sessionName(snap,fallback){
 const sid=snap?.session?.session,own=snap?.session?.name;
 if(own&&own!=='Session')return own;
 return snap?.contacts?.sessions?.[sid]?.name||(sid?'Session '+sid.slice(0,4):own||fallback||'Session');
}
export const joinedSessions=()=>sessionList().filter(s=>s.joined);

// Every Session this Device knows, last on air first, each with a switch, on Home and
// behind the logo in this Device's row. On joins it, off leaves it; several can be on.
// With none, Home's switch creates this Device's own group.
export function knownSessions(state){
 const saved=state.contacts?.sessions||{};
 const live=joinedSessions().map(s=>{const snap=s.snapshot||{},others=(snap.devices||[]).filter(d=>!d.local&&d.state==='authorized'),key=snap.session?.session||s.id;
  return {key,slot:s.id,name:sessionName(snap,s.name),at:saved[key]?.on_air||0,
   air:onAirStatus(snap).look==='open',note:others.length?others.map(d=>{const p=nameParts(device(d.id).name);return p.given||[p.model,p.kind].filter(Boolean).join(' ');}).join(', '):'Only this Device so far'};}),
  known=new Set(live.map(s=>s.key));
 const off=Object.entries(saved).filter(([sid])=>!known.has(sid))
  .map(([sid,s])=>({key:sid,name:s.name||'Session '+sid.slice(0,4),at:s.on_air||0,link:s.link,
   note:s.on_air?'Last on air '+day(s.on_air):s.last?'Last used '+day(s.last):''}));
 // Only audio moves a Session: switching it on or off leaves the order alone.
 return [...live,...off].sort((a,b)=>b.at-a.at||a.name.localeCompare(b.name)||a.key.localeCompare(b.key));
}
const day=seconds=>new Date(seconds*1000).toLocaleDateString([],{weekday:'short',day:'numeric',month:'short'});
function setList(list,html){
 if(renderedLists.get(list)===html)return;
 const next=document.createElement('template');next.innerHTML=html;patchChildren(list,next.content);renderedLists.set(list,html);
}

// A Session's switch: on takes part in it, off leaves it.
export function sessionSwitch(joined,data,name,busy,reason=''){
 const hint=reason||(busy?BUSY:joined?'Turn off: this Device leaves the Session and keeps its privileges':'Turn on');
 return `<button type="button" class="toggle session-switch" role="switch" aria-checked="${busy?'mixed':joined}" aria-label="${e(name)}" title="${e(hint)}" ${data} ${reason||busy?'disabled':''}></button>`;
}

// The first Session is this Device's group; later ones carry its name, with the date when that is taken.
export function suggestSessionName(state,deviceName,all=knownSessions(state)){
 const p=nameParts(state.device_name||deviceName),name=p.given||[p.model,p.kind].filter(Boolean).join(' ')||'My Session';
 if(!all.length)return name+"'s group";
 const taken=new Set(all.map(s=>s.name)),dated=name+' '+new Date().toLocaleDateString([],{day:'numeric',month:'short'});
 for(let n=1;;n++){const next=n===1?name:n===2?dated:`${dated} (${n-1})`;if(!taken.has(next))return next;}
}

export function renderSessionLists({state,current,pending,ready,deviceName,actions=()=>''}){
 // The name of a Session that is on selects it: Chat shows its messages.
 const sessionItem=(key,name,note,toggle,slot,air)=>{
  const text=`<b>${e(name)}</b><small>${air?'<span class="on-air-note">On air</span> · ':''}${e(note)}</small>`;
  return `<li data-device-id="${e(key)}">${slot?`<button type="button" class="session-text" data-current="${e(slot)}" aria-current="${slot===current}">${text}</button>`:`<span class="session-text">${text}</span>`}${toggle}${slot?actions(slot,name):''}</li>`;};
 const sessionRow=s=>sessionItem(s.key,s.name,s.note,s.slot?sessionSwitch(true,`data-leave-switch="${e(s.slot)}"`,s.name,pending.has('leave-'+s.slot))
  :sessionSwitch(false,`data-join-switch="${e(s.key)}"`,s.name,pending.has('join-'+s.key),!s.link&&'No link known yet'),s.slot,s.air);
 const all=knownSessions(state),rows=all.map(sessionRow).join('')+`<li><button type="button" class="link" data-new-session ${ready?'':'disabled'}>＋ New Session</button></li>`;
 setList($('session-list'),rows);
 $('sessions-button').dataset.on=String(all.some(s=>s.slot));
 if(all.length)setList($('home-session'),rows);
 else if(ready){const name=suggestSessionName(state,deviceName,all);setList($('home-session'),sessionItem('new',name,'Switch on to start',sessionSwitch(false,'data-create-switch',name,pending.has('create'))));}
}
