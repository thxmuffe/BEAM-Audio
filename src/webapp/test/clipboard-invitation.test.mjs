import test from 'node:test';
import assert from 'node:assert/strict';
import {invitationIn,offerFor} from '../shared/clipboard-invitation.mjs';

const link='beamaudio://s/AbC-12_xyz';
test('finds an invitation in copied text, without surrounding punctuation',()=>{
 assert.equal(invitationIn(link),link);
 assert.equal(invitationIn(`Join us: ${link}.`),link);
 assert.equal(invitationIn(`(${link})`),link);
 assert.equal(invitationIn('https://example.com'),null);
 assert.equal(invitationIn(null),null);
});
test('offers only an invitation this Device has not used, once',()=>{
 assert.equal(offerFor(link),link);
 assert.equal(offerFor(link,{sessions:{A:{link}}}),null);
 assert.equal(offerFor(link,{sessions:{A:{link:'beamaudio://s/other'}}}),link);
 assert.equal(offerFor(link,{offered:link}),null);
 assert.equal(offerFor('no link here'),null);
});
