// An invitation pasted into the opening dialog is a Join, never a Session name.
export function sessionEntry(text) {
 const value = String(text ?? '').trim();
 return /^beamaudio:\/\//i.test(value)
  ? {method: 'join_session', invitation: value}
  : {method: 'create_session', name: value};
}
