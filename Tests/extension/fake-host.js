#!/usr/bin/env node
// Stands in for the PassRat app: made-up logins and sign-in codes, and an answer per username instead of Touch ID.
const fs = require('fs'), crypto = require('crypto');
const logins = [{ id: '1', username: 'approve' }, { id: '2', username: 'refuse' }];
let data = Buffer.alloc(0);
process.stdin.on('data', (chunk) => {
  data = Buffer.concat([data, chunk]);
  if (data.length < 4 || data.length < 4 + data.readUInt32LE(0)) return;
  const ask = JSON.parse(data.subarray(4, 4 + data.readUInt32LE(0))); data = data.subarray(4 + data.readUInt32LE(0));
  fs.appendFileSync(process.env.HOST_LOG, JSON.stringify(ask) + '\n');
  const only = process.env.HOST_SITE;
  let reply = { ok: true, message: '' };
  if (ask.action === 'match') reply.logins = ask.site === only ? logins.map((l) => ({ ...l, site: only })) : [];
  if (['assign', 'create', 'register'].includes(ask.action)) {
    const code = process.env.HOST_STEP && fs.readFileSync(process.env.HOST_STEP, 'utf8');
    const info = { email: 'rat@example.com', username: 'rat', givenName: 'Test', familyName: 'Rat', name: 'Test Rat', phone: '+32 000 00 00', city: 'Testville', country: 'Belgium', birthday: '1990-12-31' };
    reply = code ? { ok: false, message: '', code } : { ok: true, message: '', details: ask.action === 'register' ? Object.fromEntries((ask.fields || []).filter((f) => info[f]).map((f) => [f, info[f]])) : {} };
    if (!code && ask.action !== 'assign' && ask.mark) reply.username = ask.username || (ask.action === 'register' ? info.email : 'made-up-name');
  }
  if (ask.action === 'codes') reply.codes = [{ id: 'c1', title: 'Shop', account: 'rat@example.com' }, { id: 'c2', title: 'Bank', account: '' }];
  if (ask.action === 'code') reply = ask.id === 'c1' ? { ok: true, message: '', digits: { now: '012345', seconds: 20, next: '678901' } } : { ok: false, message: '', code: 'notApproved' };
  if (ask.action === 'fill' && ask.id !== '1') reply = { ok: false, message: '', code: 'notApproved' };
  if (ask.action === 'match' && ask.passkey) reply.passkeys = ask.passkey.site === 'localhost' ? [{ id: 'k1', site: 'localhost', username: 'keyed' }] : [];
  if (ask.action.startsWith('passkey')) {
    const url = (data) => Buffer.from(data).toString('base64url'), name = ask.passkey.username || ask.id || '';
    const creating = ask.action === 'passkeyCreate', code = { none: 'none', another: 'another', cancel: 'cancelled', exists: 'exists' }[process.env.HOST_STEP && fs.readFileSync(process.env.HOST_STEP, 'utf8')];
    if (code) reply = { ok: false, message: '', code };
    else reply.passkey = { credential: url('credential-1'), authenticatorData: url(crypto.createHash('sha256').update(ask.passkey.site).digest()),
      clientData: url(JSON.stringify({ type: creating ? 'webauthn.create' : 'webauthn.get', challenge: ask.passkey.challenge, origin: ask.site })),
      ...(creating ? { attestation: url('attestation'), publicKey: url('public') } : { signature: url('signature'), account: url('account') }) };
  }
  const body = Buffer.from(JSON.stringify(reply)), head = Buffer.alloc(4); head.writeUInt32LE(body.length);
  setTimeout(() => process.stdout.write(Buffer.concat([head, body])), ask.action === 'fill' ? 500 : 0);
});
