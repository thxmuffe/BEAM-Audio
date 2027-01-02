import {$,why,first,BUSY} from './controls.mjs';
import {consentRequests,deviceErrors,sessionInvitations,openRequests} from './device-state.mjs';
import {device,plainName} from './store.mjs';
import {joinedSessions} from './session-list.mjs';

export function answerKey(r){return 'answer-'+r.device+'-'+r.privilege;}

export function installRequests({selection,pending,schedule,run,fail,joinLink}){
 async function acceptInvitation({invite,time}){
  const key='invite-'+invite;if(pending.has(key))return;
  pending.add(key);schedule('requests');
  try{await joinLink(invite);answeredInvitations.set(invite,time);}catch(err){fail(err.message);}
  finally{pending.delete(key);schedule();}
 }

 // Incoming requests from every live Session, in the top-left corner.
 let shownRequests='';const dismissedErrors=new Set(),answeredInvitations=new Map();
 function renderRequests(){
  const {state,current,online}=selection();
  // This Device's own errors, in red. Then its own Ask requests (Device-wide, answered by its user), then privilege requests.
  const consentKey=r=>'consent-'+(r.id||r.key);
  const own=online?consentRequests(state).map(r=>({...r,slot:current,session:'This Device',name:r.local?'':plainName(device(r.from).name),busy:pending.has(consentKey(r))})):[];
  const errors=online?deviceErrors(state).filter(x=>!dismissedErrors.has(x.key)).map(x=>({...x,error:true,info:true,name:'',session:'This Device'})):[];
  const invitations=online?sessionInvitations(joinedSessions().flatMap(s=>s.snapshot||[]),state.contacts?.sessions,answeredInvitations)
   .map(i=>({info:true,invite:i.link,time:i.time,key:i.link,text:i.text,name:plainName(device(i.from).name),session:i.via,busy:pending.has('invite-'+i.link)})):[];
  // That this Device now runs a new version (ba_update_notice), until dismissed.
  const updates=online?[state,...joinedSessions().map(s=>s.snapshot)].flatMap(s=>s?.messages||[])
   .filter(m=>m.topic==='update'&&m.sender===state.device&&m.text.startsWith('was updated')).slice(-1)
   .map(m=>({info:true,dismiss:true,key:'update '+m.text,text:'This Device '+m.text,name:'',session:'This Device'}))
   .filter(x=>!dismissedErrors.has(x.key)):[];
  const asks=[...errors,...updates,...invitations,...own,...joinedSessions().flatMap(s=>(s.snapshot&&online?openRequests(s.snapshot):[]).map(r=>({...r,slot:s.id,session:s.name,name:plainName(device(r.device).name),busy:pending.has(answerKey(r))})))];
  const count=$('requests-count');count.hidden=!asks.length;count.textContent=String(asks.length);
  $('requests-button').dataset.has=String(!!asks.length);$('requests-button').setAttribute('aria-label',asks.length?asks.length+' notifications':'Notifications');
  $('requests-button').dataset.error=String(!!errors.length);
  const signature=JSON.stringify(asks.map(r=>[r.slot,r.device,r.privilege,r.key,r.id,r.from,r.name,r.text,r.busy]));
  if(signature===shownRequests)return;shownRequests=signature;
  $('requests-list').replaceChildren(...asks.map(r=>{const li=document.createElement('li');li.className='requests-item'+(r.error?' requests-error':'');
   const p=document.createElement('p');p.textContent=r.name?r.name+' '+r.text:r.text;const small=document.createElement('small');small.textContent=r.session;p.append(document.createElement('br'),small);
   const actions=document.createElement('div');actions.className='requests-actions';
   for(const [label,allow]of r.info?[]:[['Approve',true],['Decline',false]]){const b=document.createElement('button');b.type='button';b.textContent=label;if(allow)b.className='primary';why(b,first(!!r.busy,BUSY));b.onclick=()=>r.consent?run('answer_consent',{key:r.key,id:r.id,allow},consentKey(r)):answer(r.device,r.privilege,allow,r.slot);actions.append(b);}
   const button=(label,press,primary)=>{const b=document.createElement('button');b.type='button';b.textContent=label;if(primary)b.className='primary';why(b,first(!!r.busy,BUSY));b.onclick=press;actions.append(b);};
   if(r.invite){button('Join',()=>acceptInvitation(r),true);button('Dismiss',()=>{answeredInvitations.set(r.invite,r.time);renderRequests();});}
   if(r.dismiss){const b=document.createElement('button');b.type='button';b.textContent='Dismiss';b.onclick=()=>{dismissedErrors.add(r.key);renderRequests();};actions.append(b);}
   li.append(p,actions);return li;}));
  $('requests-empty').hidden=!!asks.length;
 }
 // Choose means requests wait for you under the bell: blink it once to show where.
 function ringBell(){const bell=$('requests-button');bell.classList.remove('ring');void bell.offsetWidth;bell.classList.add('ring');}
 $('requests-button').addEventListener('animationend',ev=>ev.currentTarget.classList.remove('ring'));
 $('requests-button').onclick=()=>{const open=$('requests-panel').hidden;$('requests-panel').hidden=!open;$('requests-button').setAttribute('aria-expanded',String(open));};
 function answer(device,privilege,allow,slot=selection().current){return run(allow?'grant_privilege':'decline_privilege',{device,privilege},answerKey({device,privilege}),slot);}
 return {renderRequests,answer,ringBell};
}
