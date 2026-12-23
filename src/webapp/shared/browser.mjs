// Browser transport for the local Device HTTP service.
export async function openDevice(){
 const response=await fetch('/api/session',{signal:AbortSignal.timeout(5000)});
 if(!response.ok)throw Error('Could not open your Device.');
 return response.json();
}

export async function sendCommand(token,body){
 const response=await fetch('/api/command',{method:'POST',headers:{'Content-Type':'application/json','X-BEAM-Audio-Token':token},body:JSON.stringify(body),signal:AbortSignal.timeout(22000)});
 const data=await response.json();if(!response.ok)throw Error(data.error||'Device unavailable.');return data;
}

// Push: the Device sends each Session's state only when it changed.
export async function listen(token,onViewEvent,onConnection){
 for(let retry=false;;){
  try{
   const r=await fetch('/api/events',{headers:{'X-BEAM-Audio-Token':token}});
   if(!r.ok||!r.body)throw Error('events unavailable');
   retry=false;onConnection(true);
   const reader=r.body.pipeThrough(new TextDecoderStream()).getReader();let buffer='';
   for(;;){const {value,done}=await reader.read();if(done)break;buffer+=value;let i;
    while((i=buffer.indexOf('\n\n'))>=0){const chunk=buffer.slice(0,i);buffer=buffer.slice(i+2);
     for(const line of chunk.split('\n'))if(line.startsWith('data: '))onViewEvent(JSON.parse(line.slice(6)));}}
  }catch{/* Reconnect below. */}
  // A lost stream says nothing about the Device: offline only when it cannot be reopened.
  if(retry){onConnection(false);await new Promise(r=>setTimeout(r,2000));}
  retry=true;
 }
}
