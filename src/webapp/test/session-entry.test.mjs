import test from 'node:test';
import assert from 'node:assert/strict';
import {sessionEntry} from '../shared/session-entry.mjs';
test('opening an invitation joins instead of creating a Session named after it',()=>{
 const invitation=`beamaudio://s/${'A'.repeat(100)}`;
 assert.deepEqual(sessionEntry(`  ${invitation}  `),{method:'join_session',invitation});
 assert.deepEqual(sessionEntry(`https://avoin.audio/app/#${invitation}`),{method:'join_session',invitation});
 assert.deepEqual(sessionEntry('  Living room  '),{method:'create_session',name:'Living room'});
 // Invalid invitation content is still routed to Join for backend validation.
 assert.equal(sessionEntry('beamaudio://session/broken').method,'join_session');
});
