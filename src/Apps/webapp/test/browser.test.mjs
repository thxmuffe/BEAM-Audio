import test from 'node:test';
import assert from 'node:assert/strict';
import {openDevice,sendCommand} from '../shared/browser.mjs';

test('invalid command JSON reports the operation and HTTP response metadata only',async()=>{
 const original=globalThis.fetch;
 globalThis.fetch=async()=>new Response('',{status:200,headers:{'content-type':'application/json'}});
 try{
  await assert.rejects(sendCommand('private-token',{method:'audio_control',note:'private payload'}),
   error=>{
    assert.equal(error.message,'POST /api/command (audio_control): invalid JSON (HTTP 200; application/json; 0 bytes).');
    assert(!error.message.includes('private-token'));
    assert(!error.message.includes('private payload'));
    return true;
   });
 }finally{globalThis.fetch=original;}
});

test('invalid session JSON identifies the startup endpoint',async()=>{
 const original=globalThis.fetch;
 globalThis.fetch=async()=>new Response('<html/>',{status:502,headers:{'content-type':'text/html'}});
 try{
  await assert.rejects(openDevice(),{
   message:'GET /api/session: invalid JSON (HTTP 502; text/html; 7 bytes).'
  });
 }finally{globalThis.fetch=original;}
});

test('HTTP command errors retain the backend message and add route and status',async()=>{
 const original=globalThis.fetch;
 globalThis.fetch=async()=>Response.json({error:'Audio controls are unavailable.'},{status:503});
 try{
  await assert.rejects(sendCommand('private-token',{method:'audio_control'}),
   {message:'POST /api/command (audio_control): Audio controls are unavailable. (HTTP 503).'});
 }finally{globalThis.fetch=original;}
});
