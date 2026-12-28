import {invitationIn} from './clipboard-invitation.mjs';
// An invitation pasted into the opening dialog is a Join, never a Session name.
// It may be the bare link or a web page's address that ends with it.
export function sessionEntry(text) {
 const value = String(text ?? '').trim();
 return /^(https:\/\/\S+#)?beamaudio:\/\//i.test(value)
  ? {method: 'join_session', invitation: invitationIn(value) ?? value}
  : {method: 'create_session', name: value};
}
