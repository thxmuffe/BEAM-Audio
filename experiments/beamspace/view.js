import * as T from 'three';
import {OrbitControls} from 'three/addons/controls/OrbitControls.js';
import {GLTFExporter} from 'three/addons/exporters/GLTFExporter.js';
import {layout} from './layout.mjs';

const $ = id => document.getElementById(id);
const canvas = document.querySelector('canvas');
const snapshot = JSON.parse($('snapshot').textContent);
const valid = snapshot?.version===1 && [1,2].includes(snapshot.output_channels)
  && [1,2].includes(snapshot.input_channels) && Array.isArray(snapshot.pairs)
  && snapshot.pairs.length>0 && snapshot.pairs.every(p=>p && Array.isArray(p.bands)
    && Number.isFinite(p.arrival_ms) && Number.isFinite(p.ir_snr_db)
    && p.bands.every(b=>b && b.hz>0 && Number.isFinite(b.db)));
if (snapshot && !valid) $('error').textContent = 'Could not read the calibration. Showing simulated channels.';
let measured = valid;
$('mode').hidden = !valid;
$('mode').onclick = ()=>{measured = !measured; rebuild();};

function showResults({role,channel}) {
  const box = $('results');
  box.replaceChildren();
  if (!measured || role==='listener') return;
  const output = role==='output';
  const pairs = snapshot.pairs.filter(p=>(output?p.output_channel:p.input_channel)===channel);
  for (const p of pairs) {
    const title = document.createElement('small');
    title.textContent = 'Out '+p.output_channel+' → Mic '+p.input_channel;
    const info = document.createElement('p');
    info.textContent = p.detected ? p.arrival_ms.toFixed(3)+' ms · '+p.ir_snr_db.toFixed(1)+' dB SNR' : 'No reliable signal';
    box.append(title,info);
    if (!p.detected) continue;
    const chart = document.createElement('canvas');
    chart.width=480; chart.height=226;
    chart.style.cursor='crosshair';
    const ctx=chart.getContext('2d');
    ctx.font='20px system-ui';
    const x=hz=>52+414*Math.log10(hz/20)/3;
    const y=db=>18-2*db;
    for (const db of [0,-40,-80]) {
      ctx.fillStyle='#9eafbf'; ctx.fillText(db,0,y(db)+6);
      ctx.fillStyle='#394c59'; ctx.fillRect(52,y(db),414,1);
    }
    ctx.fillStyle='#9eafbf';
    for (const hz of [20,100,1000,10000]) ctx.fillText(hz>=1000?hz/1000+'k':hz,x(hz)-10,209);
    ctx.strokeStyle=output?'#75e1d0':'#b6a2ff'; ctx.lineWidth=4;
    ctx.beginPath();
    for(const b of p.bands) ctx.lineTo(x(b.hz),y(b.db));
    ctx.stroke();
    const label=document.createElement('p');
    label.textContent='Frequency (Hz) · Gain (dB)';
    chart.onpointermove=e=>{
      const at=e.offsetX*chart.width/chart.clientWidth;
      if (!p.bands.length) return;
      const b=p.bands.reduce((a,b)=>Math.abs(x(a.hz)-at)<Math.abs(x(b.hz)-at)?a:b);
      if (b) label.textContent=b.hz+' Hz · '+b.db.toFixed(1)+' dB';
    };
    box.append(chart,label);
  }
  if (!pairs.length) box.textContent='No measurements for this channel.';
}
const renderer = new T.WebGLRenderer({canvas, antialias:true, alpha:true});
renderer.setPixelRatio(Math.min(2, devicePixelRatio));
const scene = new T.Scene(), model = new T.Group(), guides = new T.Group();
const camera = new T.PerspectiveCamera(42,1,0.05,100);
const orbit = new OrbitControls(camera,canvas);
orbit.enablePan = false;
orbit.maxPolarAngle = Math.PI / 2;
orbit.minDistance = 1;
orbit.maxDistance = 35;
const grid = new T.GridHelper(16,16,0x557183,0x2a3946);
const light = new T.DirectionalLight(0xfff5e5,2);
light.position.set(4,8,2);
scene.add(model,guides,grid,light,new T.HemisphereLight(0xffffff,0x798aa2,1.8));

const ball = new T.SphereGeometry(0.13,32,20);
const violet = new T.MeshStandardMaterial({color:0xb6a2ff});
const gold = new T.MeshStandardMaterial({color:0xffae51});
const mint = new T.MeshStandardMaterial({color:0x50cbbb});
const white = new T.MeshStandardMaterial({color:0xffffff});
const pointer = new T.ConeGeometry(0.09,0.24,24).rotateX(-Math.PI/2);
const line = new T.LineBasicMaterial({color:0x50687a});
const tags = [];
let selected = 0;

function draw() {
  renderer.render(scene,camera);
  model.children.forEach((node,i) => {
    const p = node.position.clone().project(camera);
    Object.assign(tags[i].style,{
      left:(p.x+1)*canvas.clientWidth/2+'px', top:(1-p.y)*canvas.clientHeight/2-14+'px',
      display:Math.abs(p.z)>1?'none':'block'
    });
  });
}
function resetView() {
  const n = +$('count').value, size = +$('size').value;
  orbit.target.set(0,1.15,n<3 ? -size/2 : 0);
  camera.position.set(0,0.75,1).multiplyScalar(Math.max(4,size*3.1)).add(orbit.target);
  orbit.update();
  draw();
}
function update() {
  const nodes = model.children, listener = nodes.at(-1);
  while (guides.children.length) {
    const child = guides.children[0];
    guides.remove(child);
    child.geometry.dispose();
  }
  const segments = [];
  nodes.forEach((node,i) => {
    const p = node.position;
    const mic = node.userData.role==='microphone';
    node.material = node===listener ? gold : i===selected ? white : mic ? violet : mint;
    segments.push(p,new T.Vector3(p.x,0,p.z));
    if (node!==listener && !mic) {
      segments.push(p,listener.position);
      if (!measured && nodes.length>3) segments.push(p,nodes[(i+1)%(nodes.length-1)].position);
    }
  });
  guides.add(new T.LineSegments(new T.BufferGeometry().setFromPoints(segments),line));
  const node = nodes[selected];
  $('point').value = selected;
  $('height').value = node.position.y;
  $('level').value = node.position.y.toFixed(2)+' m';
  $('position').textContent = node.position.toArray().map((v,i)=>'XYZ'[i]+' '+v.toFixed(2)).join('  ·  ')+' m';
  $('position').textContent += node.userData.origin==='virtual'?' · Edited':' · Assumed';
  showResults(node.userData);
  draw();
}
function rebuild() {
  $('count').disabled = measured;
  if (measured) $('count').value = snapshot.output_channels;
  $('source').textContent = measured?'Measured audio · Assumed layout':'Simulated layout';
  $('mode').textContent = measured?'Explore simulation':'Restore calibration';
  $('device').textContent = measured ? [snapshot.device_name, snapshot.input_rate/1000+' kHz',
    snapshot.measured_at?new Date(snapshot.measured_at).toLocaleString():'Imported measurement'].join(' · ') : '';
  const n = +$('count').value, size = +$('size').value;
  $('layout').textContent = n===1?'Omnidirectional':n===2?'Stereo':n+' channel ring';
  $('measure').textContent = n===1?'Distance':n===2?'Speaker spacing':'Radius';
  $('total').value = n;
  $('distance').value = size.toFixed(1)+' m';
  model.clear();
  tags.splice(0).forEach(t=>t.remove());
  $('point').replaceChildren();
  selected = 0;
  const points = layout(n,size);
  if (measured) {
    const z = points[0][2];
    for (let j=0;j<snapshot.input_channels;j++)
      points.splice(n+j,0,[(j-(snapshot.input_channels-1)/2)*0.45,0.85,z+0.38]);
  }
  points.forEach((xyz,i)=>{
    const listener = i===points.length-1, mic = !listener && i>=n;
    const node = new T.Mesh(ball,listener?gold:mint);
    node.name = listener?'Listener':mic?'Microphone '+(i-n+1):measured && n===2?['Left','Right'][i]:'Channel '+(i+1);
    node.userData = {role:listener?'listener':mic?'microphone':'output', origin:'default'};
    if (!listener) node.userData.channel = mic?i-n+1:i+1;
    node.position.fromArray(xyz);
    if (listener) {
      const arrow = new T.Mesh(pointer,gold);
      arrow.position.z = -0.26;
      node.add(arrow);
    }
    model.add(node);
    $('point').add(new Option(node.name,i));
    const tag = document.createElement('span');
    tag.className = 'tag';
    tag.textContent = listener?'LISTENER':mic?'MIC '+(i-n+1):measured && n===2?node.name.toUpperCase():String(i+1).padStart(2,'0');
    if (mic) tag.style.color='#b6a2ff';
    if (listener) tag.style.color = '#ffbd75';
    canvas.parentElement.append(tag);
    tags.push(tag);
  });
  resetView();
  update();
}
$('count').oninput = $('size').oninput = rebuild;
$('point').onchange = e=>{selected = +e.target.value; update();};
$('height').oninput = e=>{
  const node = model.children[selected];
  node.position.y = +e.target.value;
  node.userData.origin = 'virtual';
  update();
};
$('reset').onclick = resetView;
const ray = new T.Raycaster();
canvas.onclick = e=>{
  ray.setFromCamera({x:2*e.offsetX/canvas.clientWidth-1,y:1-2*e.offsetY/canvas.clientHeight},camera);
  const hit = ray.intersectObjects(model.children,false)[0];
  if (hit) {selected = model.children.indexOf(hit.object); update();}
};
$('save').onclick = async ()=>{
  try {
    const copy = model.clone();
    for (const node of copy.children) if (node.userData.role!=='listener') node.material = node.userData.role==='output'?mint:violet;
    const bytes = await new GLTFExporter().parseAsync(copy,{binary:true,trs:true});
    const link = document.createElement('a');
    link.href = URL.createObjectURL(new Blob([bytes],{type:'model/gltf-binary'}));
    link.download = 'beamspace.glb';
    link.click();
    setTimeout(()=>URL.revokeObjectURL(link.href),10000);
  } catch (error) { $('error').textContent = error.message; }
};
orbit.addEventListener('change',draw);
new ResizeObserver(()=>{
  const {clientWidth:w,clientHeight:h} = canvas;
  renderer.setSize(w,h,false);
  camera.aspect = w/h;
  camera.updateProjectionMatrix();
  draw();
}).observe(canvas);
rebuild();
