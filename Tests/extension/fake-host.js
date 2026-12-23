#!/usr/bin/env node
// Stands in for the PassRat app: made-up logins, and an answer per username instead of Touch ID.
const fs = require('fs');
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
  if (ask.action === 'fill' && ask.id !== '1') reply = { ok: false, message: '', code: 'notApproved' };
  const body = Buffer.from(JSON.stringify(reply)), head = Buffer.alloc(4); head.writeUInt32LE(body.length);
  setTimeout(() => process.stdout.write(Buffer.concat([head, body])), ask.action === 'fill' ? 500 : 0);
});
