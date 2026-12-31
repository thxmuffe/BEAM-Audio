// The window's one source of truth. Every open Session's state lands here; each
// Device has exactly one record, whatever Sessions it appears in. Views never
// keep their own copy: they read from here and redraw when told something changed.
//
// Events: 'change' (slot and changed fields) and 'device' (detail = Device id,
// only when that Device's own record changed).
export const store = new EventTarget();
const sessions = new Map(); // slot id -> {id, name, joined, snapshot, key}
const devices = new Map();  // Device id -> {id, name, local, air, mic, muted, playing}
const deviceKeys = new Map();
let order = [];

// What a page shows, without readings that change on every look (the Device
// side sends the same reduction, so change detection matches on both sides).
export function view(snap = {}) {
 const {receptions, diagnostics, request_id, error, ...rest} = snap;
 const audio = snap.audio || {};
 return {...rest,
  clock: {state: snap.clock?.state, offset_policy: snap.clock?.offset_policy},
  handler: {audio: Object.fromEntries(Object.entries(snap.handler?.audio || {}).map(([k, r]) => [k, {state: r?.state, error: r?.error,
   meter: r?.meter && {peak_db: r.meter.peak_db, volume_pct: r.meter.volume_pct, meter_stage: r.meter.meter_stage, output_name: r.meter.output_name}}])),
            audio_controls: snap.handler?.audio_controls},
  audio: {offers: (audio.offers || []).map(o => ({device: o.device, source_key: o.source_key, incarnation: o.incarnation, paused: o.paused})),
          subscriptions: Object.fromEntries(Object.entries(audio.subscriptions || {}).map(([k, i]) => [k, {state: i?.state, device: i?.device, playing: i?.playing}]))},
  managed: {name: snap.managed?.name}};
}

// A Device's name in parts: the name given to it (Azure-1…), model (Mac,
// iPhone 12 mini…), what kind (Web…) and short id. Runtime names look like
// "Mac | BC-… | Web | 65013 | A149E45C"; names people gave a Device ("Living
// room") have no parts and stay as they are. A second part in “quotes” is a
// name given to the Device and is shown. One that refines the first ("iPhone |
// iPhone 12 mini") is the model shown, as is an Android phone's; any other (a host
// name) stays out of sight.
export function nameParts(name = '') {
 const parts = String(name).split(' | ').map(p => p.trim()).filter(Boolean);
 if (parts.length < 2) return {given: '', model: String(name), kind: '', id: ''};
 const id = /^[0-9A-F]{6,16}$/i.test(parts.at(-1)) ? parts.pop() : '';
 const given = /^“.+”$/.test(parts[1] || '') ? parts[1].slice(1, -1) : '';
 const refines = parts[1]?.startsWith(parts[0] + ' ') || (parts[0] === 'Android' && parts[1] && !given);
 const model = refines ? parts[1] : parts[0];
 return {given, model, kind: parts.includes('Web') ? 'Web' : '', id};
}
// The computer a Device runs on, by the name in its label: the same for a Mac's
// app and its web app. A phone gives only its model and a given name (in
// quotes) hides the computer's, so neither tells.
export const computerName = name => {
 const [kind, host, ...rest] = String(name || '').split(' | ').map(p => p.trim());
 return rest.length && host && !host.startsWith('“') && kind !== 'iPhone' && kind !== 'Android' ? host : null;
};
// The same text as swarm_device_label:human/1; the hex end is identity, not a name.
export const plainName = name => { const p = nameParts(name); return [p.given, p.model, p.kind].filter(Boolean).join(' '); };
export const session = id => sessions.get(id);
export const sessionList = () => order.map(id => sessions.get(id)).filter(Boolean);
export const device = id => devices.get(id) || {id, name: String(id || '').slice(0, 12), local: false};
export const deviceIds = () => [...devices.keys()];

// The Device's list of Session slots (from list_sessions or the push stream).
export function setSessions(tabs) {
 const ids = tabs.map(t => t.id);
 let changed = ids.join('\n') !== order.join('\n');
 for (const id of [...sessions.keys()]) if (!ids.includes(id)) { sessions.delete(id); changed = true; }
 for (const t of tabs) {
  const s = sessions.get(t.id) || {id: t.id, snapshot: null};
  const joined = 'session' in t ? t.session !== null : !!s.joined;
  if (s.name !== t.name || s.joined !== joined) changed = true;
  s.name = t.name; s.joined = joined; sessions.set(t.id, s);
 }
 order = ids;
 if (changed) { rebuild(); store.dispatchEvent(new Event('change')); }
 return changed;
}

// One Session's state. Returns false (and tells nobody) when nothing visible changed.
export function applySnapshot(id, snap) {
 if (!id || !snap) return false;
 const s = sessions.get(id) || {id, name: snap.session?.name || 'Session', joined: false};
 // Pushed views carry no chat: it arrives as additions (applyChat).
 if (!('messages' in snap) && s.snapshot?.messages) snap = {...snap, messages: s.snapshot.messages};
 const projected = view(snap);
 const previous = s.fields || new Map();
 const fields = new Map(Object.entries(projected).map(([field, value]) => [field, JSON.stringify(value)]));
 const changed = [...new Set([...fields.keys(), ...previous.keys()])].filter(field => fields.get(field) !== previous.get(field));
 s.snapshot = snap;
 if (!changed.length) return false;
 s.fields = fields;
 const active = !!snap.session?.state && snap.session.state !== 'idle';
 s.joined = active; if (active && snap.session?.name) s.name = snap.session.name;
 sessions.set(id, s); if (!order.includes(id)) order = [...order, id];
 if (changed.some(field => ['device', 'device_name', 'devices', 'handler', 'audio', 'live'].includes(field))) rebuild();
 store.dispatchEvent(new CustomEvent('change', {detail: {id, fields: changed}}));
 return true;
}

// Chat lines added to a Session, and the ids of lines that left its bounded
// history. A line already held is not added twice.
export const messageKey = m => m.id || [m.sender, m.time, m.text].join('|');
export function applyChat(id, add = [], remove = [], reset = false) {
 const s = sessions.get(id);
 if (!s?.snapshot) return false;
 const gone = new Set(remove), held = new Set();
 const kept = (reset ? [] : s.snapshot.messages || []).filter(m => !gone.has(messageKey(m)) && !held.has(messageKey(m)) && held.add(messageKey(m)));
 const fresh = add.filter(m => !held.has(messageKey(m)) && held.add(messageKey(m)));
 if (!reset && !fresh.length && kept.length === (s.snapshot.messages || []).length) return false;
 s.snapshot = {...s.snapshot, messages: [...kept, ...fresh]};
 s.fields?.set('messages', JSON.stringify(s.snapshot.messages));
 store.dispatchEvent(new CustomEvent('change', {detail: {id, fields: ['messages']}}));
 return true;
}

// Device records from every Session: names from the live lists, what each is sending from the audio offers, our own speaker from our state.
function rebuild() {
 const next = new Map();
 const put = (id, fields) => { if (!id) return; const d = next.get(id) || {id, name: '', local: false, air: false, mic: false}; next.set(id, Object.assign(d, fields)); };
 for (const s of sessions.values()) {
  const snap = s.snapshot; if (!snap) continue;
  for (const d of snap.devices || []) put(d.id, {...(d.name ? {name: d.name} : {}), local: !!d.local || d.id === snap.device});
  if (snap.device) {
   const audio = snap.handler?.audio || {}, me = next.get(snap.device) || {};
   put(snap.device, {local: true, name: me.name || snap.device_name || 'This Device',
    air: me.air || audio.broadcast?.state === 'running', mic: me.mic || audio.microphone?.state === 'running',
    muted: !!snap.live?.muted, playing: audio.speaker?.state === 'running'});
  }
  for (const o of snap.audio?.offers || []) {
   if (o.paused) continue;
   const d = next.get(o.device) || {};
   put(o.device, {air: d.air || o.source_key === 'default-output' || !!o.source_key?.startsWith('bridge:'), mic: d.mic || o.source_key === 'microphone'});
  }
 }
 for (const [id, d] of next) { if (!d.name) d.name = id.slice(0, 12); }
 // Disambiguate identical visible names without exposing the computer name.
 const labels = new Map();
 for (const d of next.values()) {
  const {given,model,kind} = nameParts(d.name);
  const label = [given,model,kind].join('|'), other = labels.get(label);
  if (other) other.duplicateName = d.duplicateName = true;
  else labels.set(label,d);
 }
 devices.clear(); for (const [id, d] of next) devices.set(id, d);
 for (const [id, d] of next) {
  const key = JSON.stringify(d);
  if (deviceKeys.get(id) !== key) { deviceKeys.set(id, key); store.dispatchEvent(new CustomEvent('device', {detail: id})); }
 }
 for (const id of [...deviceKeys.keys()]) if (!next.has(id)) deviceKeys.delete(id);
}
