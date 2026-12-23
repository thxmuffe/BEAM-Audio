// A beamaudio: link newly copied to the clipboard is offered as a Join, unless
// this Device already remembers that Session. Each Session has one permanent
// link, so a remembered link means it has been used here.
export function invitationIn(text) {
 const match = String(text ?? '').match(/beamaudio:\/\/\S+/i);
 return match ? match[0].replace(/[.,;:!?)\]'"»]+$/, '') : null;
}
// sessions: the Device's remembered Sessions (contacts.sessions), each with its
// link. offered: the link already offered, so one copy opens Join only once.
export function offerFor(text, {sessions = {}, offered = null} = {}) {
 const link = invitationIn(text);
 if (!link || link === offered) return null;
 return Object.values(sessions || {}).some(s => s?.link === link) ? null : link;
}
