// Browser transport for the local Device HTTP service.
async function responseJSON(response,request){
 const type=response.headers.get('content-type')||'no content-type';
 let text;
 try{text=await response.text();}
 catch(err){throw Error(`${request}: response body read failed (HTTP ${response.status}, ${type}; ${err.message}).`);}
 let data;
 try{data=JSON.parse(text);}
 catch{
  const size=new TextEncoder().encode(text).byteLength;
  throw Error(`${request}: invalid JSON (HTTP ${response.status}; ${type}; ${size} bytes).`);
 }
 if(!response.ok)throw Error(`${request}: ${data.error||'request failed'} (HTTP ${response.status}).`);
 return data;
}

export async function openDevice(){
 const response=await fetch('/api/session',{signal:AbortSignal.timeout(5000)});
 return responseJSON(response,'GET /api/session');
}

export async function sendCommand(token,body){
 const response=await fetch('/api/command',{method:'POST',headers:{'Content-Type':'application/json','X-BEAM-Audio-Token':token},body:JSON.stringify(body),signal:AbortSignal.timeout(22000)});
 return responseJSON(response,`POST /api/command (${body.method||'unknown command'})`);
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
