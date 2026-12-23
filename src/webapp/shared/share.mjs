import {$,setText,setValue,why,first,NO_SESSION,OFFLINE} from './controls.mjs';
import {escapeHTML as e,isActive} from './device-state.mjs';
import {invitationIn} from './clipboard-invitation.mjs';

export function installShare({selection,otherSessions,command,pending,schedule,
                              openDialog,field,native,onCopy,invitePage,shareTitle}){
 $('share').innerHTML=`
<div class="section-heading"><h2 id="share-title">Invite</h2></div>
<p class="muted" id="share-note"></p>
<div class="share-actions"><button id="share-os" class="primary" type="button">Share…</button><button id="share-copy" type="button">Copy link</button><button id="share-web" type="button">Open in web</button></div>
<label class="field" for="share-link">Invitation link</label><input id="share-link" type="text" readonly spellcheck="false">
<p id="share-error" role="alert"></p>
<div id="share-qr" class="share-qr"></div>
<div id="share-invite-row" hidden><label class="field" for="share-target" id="share-invite-label"></label><div class="share-target"><select id="share-target"></select><button id="share-invite" type="button" disabled>Invite…</button></div></div>
<p class="muted" id="share-invite-note"></p>
`;
 // Invite: the current Session's reusable link, shared through the OS where possible, copied, or shown as a QR code.
 let shareLink='',shareFor=null,shareQR='';
 async function loadShare(id){
  shareFor=id;$('share-error').textContent='';
  try{const r=await command('invitation');if(shareFor!==id)return;shareLink=typeof r?.result==='string'?r.result:r?.result?.invitation||'';}
  catch(err){$('share-error').textContent=err.message;}
  schedule();
 }
 // Ask the Devices of the current Session to another one that is on. Its link goes
 // to the current Session's chat only, and only once confirmed.
 function inviteDevices(){
  const {state,current:from}=selection(),to=otherSessions().find(s=>s.id===$('share-target').value);
  if(!to||!isActive(state))return;
  const audience=state.session?.name||'this Session',name=to.snapshot.session.name||to.name;
  openDialog('Invite Devices',`<p>Want to invite all devices from session <b>${e(audience)}</b> to <b>${e(name)}</b>?</p>`,'Confirm',async()=>{
   const r=await command('invitation',{},'invitation-'+to.id,to.id),link=typeof r?.result==='string'?r.result:r?.result?.invitation;
   if(!link)throw Error('No invitation for that Session yet. Try again.');
   await command('send',{text:`invites you to ${name.slice(0,80)}: ${link}`},'send',from);
   setText($('share-invite-note'),`Invitation to ${name} sent.`);
  });
 }
 function renderShare({state,online,active}){
  const ready=online&&active&&state.session?.state==='authorized',id=state.session?.session;
  if(!ready)resetShare();
  if(ready&&id!==shareFor&&!pending.has('invitation'))loadShare(id);
  const link=ready&&id===shareFor&&shareLink?webLink(shareLink):'';
  setText($('share-title'),active?'Invite to '+(state.session?.name||'Session'):'Invite');
  setText($('share-note'),!active?'No session':!link?'Preparing the invitation…':'A reusable link with no expiry. Anyone with it can ask to join.');
  setValue($('share-link'),link);
  $('share-os').hidden=!(native||navigator.share);$('share-web').hidden=!invitePage;for(const b of [$('share-os'),$('share-copy'),$('share-web')])why(b,first(!active,NO_SESSION,!online,OFFLINE,!link,'Preparing the invitation. A moment.'));
  const others=otherSessions(),target=$('share-target'),options=others.map(s=>`<option value="${e(s.id)}">${e(s.name)}</option>`).join('');
  if(target.dataset.options!==options){const chosen=target.value;target.innerHTML=options;target.dataset.options=options;if(others.some(s=>s.id===chosen))target.value=chosen;
   setText($('share-invite-note'),others.length?'Each Device gets a notification and decides itself.':'To invite the Devices here to another Session, switch it on too.');}
  $('share-invite-row').hidden=!others.length||!active;
  setText($('share-invite-label'),`Invite the Devices in ${state.session?.name||'this Session'} to`);
  why($('share-invite'),first(!active,NO_SESSION,!online,OFFLINE));
  if(link!==shareQR){shareQR=link;$('share-qr').replaceChildren();if(link&&globalThis.qrcode){const qr=qrcode(0,'M');qr.addData(link);qr.make();$('share-qr').innerHTML=qr.createSvgTag({cellSize:5,margin:16,scalable:true,title:'Invitation QR code'});}}
 }

 function showLink(name,bare){
  const link=webLink(bare);
  openDialog('Invitation to '+(name||'Session'),field('saved-link','Invitation link',link,'text','readonly')+'<div class="share-actions"><button type="button" id="saved-copy">Copy link</button><button type="button" id="saved-share" class="primary" hidden>Share…</button></div>',null,null);
  $('saved-copy').onclick=async()=>{try{await copy(link);$('saved-copy').textContent='Copied';}catch{$('saved-link').select();$('task-error').textContent='Select the link and copy it.';}};
  if(native||navigator.share){$('saved-share').hidden=false;$('saved-share').onclick=()=>shareOut(link).catch(err=>{if(err?.name!=='AbortError')$('task-error').textContent=err.message;});}
 }
 // With an invitation page, people get its web address: it opens the app where that
 // is installed and explains itself where it is not. The link follows '#', so the
 // website never receives it.
 const webLink=link=>invitePage?invitePage+'#'+link:link;
 // A link copied here is never offered back as a new invitation to join.
 const copy=link=>{onCopy(invitationIn(link)??link);return native?native.copy(link):navigator.clipboard.writeText(link);};
 const openWeb=url=>native?.open?native.open(url):Promise.resolve(window.open(url,'_blank','noopener'));
 const shareOut=link=>native?native.share(link):navigator.share({title:shareTitle,text:link});

 $('share-invite').onclick=inviteDevices;
 $('share-os').onclick=()=>{const link=$('share-link').value;if(link)shareOut(link).catch(err=>{if(err?.name!=='AbortError')$('share-error').textContent=err.message;});};
 $('share-web').onclick=()=>{const link=$('share-link').value;if(link)Promise.resolve(openWeb(link)).catch(err=>{$('share-error').textContent=err.message;});};
 $('share-copy').onclick=async()=>{const link=$('share-link').value;if(!link)return;try{await copy(link);$('share-copy').textContent='Copied';setTimeout(()=>{$('share-copy').textContent='Copy link';},1500);}catch{$('share-link').select();$('share-error').textContent='Select the link and copy it.';}};
 function resetShare(){shareFor=null;shareLink='';}
 return {renderShare,showLink,resetShare};
}
