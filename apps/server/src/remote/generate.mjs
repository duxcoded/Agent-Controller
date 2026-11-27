import {newCredential} from './auth.mjs';
// Run interactively in a trusted terminal. Token shown once; never commit it.
console.log(JSON.stringify(newCredential(),null,2));
