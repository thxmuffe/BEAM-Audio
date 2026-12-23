const $=id=>document.getElementById(id);
// Update in place: never replace a node the user may be typing in or pointing at.
const setText=(node,text)=>{if(node.textContent!==text)node.textContent=text;};
const setValue=(input,value)=>{if(document.activeElement!==input&&input.value!==String(value))input.value=value;};
// A disabled control says why, and what to do, in its native hover hint.
// `reason` is the first that applies (or empty); `normal` is the hint otherwise.
const NO_SESSION='Turn on a Session first.',OFFLINE='This Device is not responding. Wait for it to reconnect, or restart the app.',BUSY='Working on it. Try again in a moment.';
function why(el,reason,normal='',hintOn=el){el.disabled=!!reason;hintOn.title=reason||normal;}
const first=(...pairs)=>{for(let i=0;i<pairs.length;i+=2)if(pairs[i])return pairs[i+1];return '';};
export {$,setText,setValue,NO_SESSION,OFFLINE,BUSY,why,first};
