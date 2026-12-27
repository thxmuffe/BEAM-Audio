// Update the light DOM without recreating custom elements or their stylesheets.
const key = node => node.nodeType === 1 ? (node.getAttribute('data-device-id') || node.id || null) : null;
const matches = (a, b) => a && a.nodeType === b.nodeType && a.nodeName === b.nodeName && key(a) === key(b);
export function patchChildren(parent, template) {
 let cursor = parent.firstChild;
 for (const next of template.childNodes) {
  let current = cursor;
  if (!matches(current, next) && key(next)) current = [...parent.childNodes].find(n => matches(n, next));
  if (!matches(current, next)) {
   const added = next.cloneNode(true);
   parent.insertBefore(added, cursor); cursor = added.nextSibling;
   continue;
  }
  if (current !== cursor) parent.insertBefore(current, cursor);
  if (current.nodeType === 1) {
   // Disclosure state belongs to the user's interaction, not a snapshot.
   const preserve = name => current.localName === 'details' && name === 'open';
   for (const attr of [...current.attributes]) if (!preserve(attr.name) && !next.hasAttribute(attr.name)) current.removeAttribute(attr.name);
   for (const attr of next.attributes) if (!preserve(attr.name) && current.getAttribute(attr.name) !== attr.value) current.setAttribute(attr.name, attr.value);
   // A choice shows what the Device reports, even after the person clicked it.
   if (current.localName === 'input' && (current.type === 'radio' || current.type === 'checkbox')) current.checked = next.hasAttribute('checked');
   patchChildren(current, next);
  } else if (current.nodeValue !== next.nodeValue) current.nodeValue = next.nodeValue;
  cursor = current.nextSibling;
 }
 while (cursor) { const next = cursor.nextSibling; cursor.remove(); cursor = next; }
}
