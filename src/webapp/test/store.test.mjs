import test from 'node:test';
import assert from 'node:assert/strict';
import {store,setSessions,applySnapshot,device,deviceIds,session, computerName} from '../shared/store.mjs';

const snap=(name,devices,extra={})=>({device:'ME',device_name:'My Mac',session:{state:'authorized',name},devices,contacts:{},handler:{audio:{}},audio:{offers:[]},live:{muted:false},...extra});

test('one record per Device, however many Sessions it is in; told only when it changes',()=>{
 const told=[];store.addEventListener('device',e=>told.push(e.detail));
 setSessions([{id:'A',name:'IRON',session:'X'},{id:'B',name:'BRONZE',session:'Y'}]);
 applySnapshot('A',snap('IRON',[{id:'ME',local:true},{id:'LAP',name:'Living room',state:'authorized'}]));
 applySnapshot('B',snap('BRONZE',[{id:'ME',local:true},{id:'LAP',name:'Living room',state:'hello'}]));
 assert.equal(deviceIds().filter(id=>id==='LAP').length,1);
 assert.equal(device('LAP').name,'Living room');
 // The same state again changes nothing and tells nobody.
 told.length=0;
 assert.equal(applySnapshot('A',snap('IRON',[{id:'ME',local:true},{id:'LAP',name:'Living room',state:'authorized'}])),false);
 assert.deepEqual(told,[]);
 // Readings that change on every look are not a change.
 assert.equal(applySnapshot('A',snap('IRON',[{id:'ME',local:true},{id:'LAP',name:'Living room',state:'authorized'}],{clock:{state:'synchronized',offset_ns:123}})),true);
 told.length=0;
 assert.equal(applySnapshot('A',snap('IRON',[{id:'ME',local:true},{id:'LAP',name:'Living room',state:'authorized'}],{clock:{state:'synchronized',offset_ns:456}})),false);
 // Going on air in one Session updates the one record, and only that Device is told.
 applySnapshot('B',snap('BRONZE',[{id:'ME',local:true},{id:'LAP',name:'Living room',state:'hello'}],{audio:{offers:[{device:'LAP',source_key:'default-output'}]}}));
 assert.equal(device('LAP').air,true);assert.deepEqual(told,['LAP']);
 assert.equal(session('B').name,'BRONZE');
});
test('Device names: model, kind and short id; given names stay as they are',async()=>{
 const {nameParts,plainName}=await import('../shared/store.mjs');
 assert.deepEqual(nameParts('Mac | BC-CG69GYK56R | Web | 65013 | A149E45C'),{given:'',model:'Mac',kind:'Web',id:'A149E45C'});
 assert.deepEqual(nameParts('Linux | “Azure-1” | 17A924C7'),{given:'Azure-1',model:'Linux',kind:'',id:'17A924C7'});
 assert.equal(plainName('Linux | “Azure-1” | 17A924C7'),'Azure-1 · Linux · 17A924C7');
 assert.equal(plainName('Mac | “Kitchen” | Web | 65013 | A149E45C'),'Kitchen · Mac · Web · A149E45C');
 assert.equal(plainName('iPhone | A9A23750'),'iPhone · A9A23750');
 assert.equal(plainName('iPhone | iPhone 12 mini | F2447ECC'),'iPhone 12 mini · F2447ECC');
 assert.equal(plainName('iPhone | iPhoneX | F2447ECC'),'iPhone · F2447ECC');
 assert.equal(plainName('Android | Pixel 9 | F2447ECC'),'Pixel 9 · F2447ECC');
 assert.equal(plainName('Android | “Kitchen” | F2447ECC'),'Kitchen · Android · F2447ECC');
 assert.equal(plainName('Android | F2447ECC'),'Android · F2447ECC');
 assert.equal(plainName('Mac | BC-CG69GYK56R | F3F37F0D'),'Mac · F3F37F0D');
 assert.equal(plainName('CLI Mac | Test Mac | 28343654'),'CLI Mac · 28343654');
 assert.equal(plainName('Living room'),'Living room');
});

test('a paused publication does not mark its Device on air',()=>{
 setSessions([{id:'paused',name:'Paused',session:'PAUSED'}]);
 applySnapshot('paused',snap('Paused',[{id:'LAP',name:'Living room'}],{
  audio:{offers:[{device:'LAP',source_key:'default-output',paused:true}]}
 }));
 assert.equal(device('LAP').air,false);
});

test('speaker OS volume updates are retained and notify the UI',()=>{
 setSessions([{id:'volume',name:'Volume',session:'VOLUME'}]);
 const snapshot=(volume,age=20,output='Speakers')=>snap('Volume',[],{handler:{audio:{speaker:{state:'running',meter:{volume_pct:volume,meter_age_ms:age,output_name:output}}}}});
 assert.equal(applySnapshot('volume',snapshot(25)),true);
 assert.equal(applySnapshot('volume',snapshot(72)),true);
 assert.equal(session('volume').snapshot.handler.audio.speaker.meter.volume_pct,72);
 assert.equal(applySnapshot('volume',snapshot(72,70)),false);
 assert.equal(session('volume').snapshot.handler.audio.speaker.meter.meter_age_ms,70);
 assert.equal(applySnapshot('volume',snapshot(72,70,'USB headset')),true);
 assert.equal(session('volume').snapshot.handler.audio.speaker.meter.output_name,'USB headset');
});

test('chat arrives as additions; pushed views keep the chat already held', async () => {
 const {applySnapshot,applyChat,session}=await import('../shared/store.mjs');
 const m=id=>({id,sender:'S',time:1,text:id});
 applySnapshot('chat-tab',{device:'D',session:{state:'authorized',name:'S'},messages:[m('a')]});
 assert.equal(applyChat('chat-tab',[m('a'),m('b')],[]),true);
 assert.deepEqual(session('chat-tab').snapshot.messages.map(x=>x.id),['a','b']);
 applySnapshot('chat-tab',{device:'D',session:{state:'authorized',name:'Renamed'}});
 assert.deepEqual(session('chat-tab').snapshot.messages.map(x=>x.id),['a','b']);
 assert.equal(applyChat('chat-tab',[m('c')],['a']),true);
 assert.deepEqual(session('chat-tab').snapshot.messages.map(x=>x.id),['b','c']);
 assert.equal(applyChat('chat-tab',[m('c')],[]),false);
});

test('Devices on one computer share its name; iPhones and given names do not tell', () => {
  assert.equal(computerName('Mac | BC-1 | E1A4F696'), 'BC-1');
  assert.equal(computerName('Mac | BC-1 | Web | 8766 | 6C820ADE'), 'BC-1');
  assert.equal(computerName('CLI Mac | BC-1 | 11112222'), 'BC-1');
  for (const name of ['iPhone | iPhone XR | CC18C805', 'Android | Pixel 9 | CC18C805', 'Linux | “Azure-1” | 11112222', 'Mac | 11112222', '', undefined]) assert.equal(computerName(name), null);
});

test('identical visible Mac names are distinguished only while both are present',()=>{
 setSessions([{id:'M',name:'Music',session:'M'}]);
 const mac = id => ({id, name:'Mac | host-'+id+' | ABCD1234'});
 applySnapshot('M',snap('Music',[mac('AAAA'),mac('BBBB')]));
 assert.ok(device('AAAA').duplicateName && device('BBBB').duplicateName);
 applySnapshot('M',snap('Music',[mac('AAAA')]));
 assert.ok(!device('AAAA').duplicateName);
});
