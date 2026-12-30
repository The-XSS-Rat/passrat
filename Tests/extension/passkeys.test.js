const test = require('node:test'), assert = require('node:assert/strict');
const { page, credentials, settle } = require('./helpers.js');

const b64 = (text) => Buffer.from(text).toString('base64url');
const ID = b64('credential-1');
const bytes = (list) => new Uint8Array(list);
const text = (buffer) => new TextDecoder().decode(buffer);
const plain = (value) => structuredClone(value);
const pending = (options) => new Promise((_, reject) => options?.signal?.addEventListener('abort', () => reject(options.signal.reason)));

// What PassRat answers for a made-up passkey.
const OK = { ok: true, passkey: { credential: b64('credential-1'), authenticatorData: b64('auth'), clientData: b64('{"type":"webauthn.create"}'), attestation: b64('att'), publicKey: b64('pub'), signature: b64('sig'), account: b64('account') } };

/** A login page with PassRat's bridge and the passkey script loaded, and Chrome's own passkeys stood in. */
function passkeys({ reply = () => OK, natives, bridged = true, body = '' } = {}) {
  const p = page({ body });
  const chromes = credentials(p.win, natives);
  const sent = p.answer(reply);
  if (bridged) p.load('bridge.js');
  p.load('passkeys.js');
  return { ...p, sent, chromes, nav: p.win.navigator.credentials };
}

const CREATE = { challenge: bytes([1, 2, 250]), rp: { name: 'x', id: 'login.example' }, user: { id: bytes([9]), name: 'keyed', displayName: 'K' }, pubKeyCredParams: [{ type: 'public-key', alg: -7 }] };
const GET = { challenge: bytes([7]), rpId: 'login.example', allowCredentials: [{ type: 'public-key', id: bytes([1, 2]) }] };

test('a passkey made in PassRat is handed to the page as a real-looking credential', async () => {
  const p = passkeys();
  const made = await p.nav.create({ publicKey: { ...CREATE, extensions: { credProps: {} } } });
  assert.deepEqual(plain(p.sent), [{ action: 'passkeyCreate', passkey: { site: 'login.example', challenge: 'AQL6', account: 'CQ', username: 'keyed', credentials: [] } }]);
  assert.equal(made.id, ID);
  assert.equal(text(made.rawId), 'credential-1');
  assert.equal(made.type, 'public-key');
  assert.equal(made.authenticatorAttachment, 'platform');
  assert.equal(JSON.parse(text(made.response.clientDataJSON)).type, 'webauthn.create');
  assert.equal(Buffer.from(made.response.attestationObject).toString(), 'att');
  assert.equal(Buffer.from(made.response.getPublicKey()).toString(), 'pub');
  assert.equal(Buffer.from(made.response.getAuthenticatorData()).toString(), 'auth');
  assert.equal(made.response.getPublicKeyAlgorithm(), -7);
  assert.deepEqual(plain(made.response.getTransports()), ['internal']);
  assert.deepEqual(plain(made.getClientExtensionResults()), { credProps: { rk: true } });
  const json = made.toJSON();
  assert.equal(json.id, ID);
  assert.equal(json.response.attestationObject, b64('att'));
  assert.equal(json.clientExtensionResults.credProps.rk, true);
  assert.equal(p.chromes.create.length, 0, 'Chrome was not asked');
});

test('the app saying the account already has a passkey, or that the user cancelled, rejects like Chrome does', async () => {
  const exists = passkeys({ reply: () => ({ ok: false, code: 'exists' }) });
  await assert.rejects(exists.nav.create({ publicKey: CREATE }), { name: 'InvalidStateError' });
  const cancelled = passkeys({ reply: () => ({ ok: false, code: 'cancelled' }) });
  await assert.rejects(cancelled.nav.create({ publicKey: CREATE }), { name: 'NotAllowedError' });
  const signIn = passkeys({ reply: () => ({ ok: false, code: 'exists' }) });
  await assert.rejects(signIn.nav.get({ publicKey: GET }), { name: 'InvalidStateError' });
});

test('any other refusal lets Chrome make the passkey, as it always did', async () => {
  const p = passkeys({ reply: () => ({ ok: false, code: 'none' }) });
  assert.equal(await p.nav.create({ publicKey: CREATE }), 'native create');
  assert.equal(p.chromes.create.length, 1);
  assert.equal(p.chromes.create[0].self, p.nav, 'Chrome is called on the same container');
});

test('with no PassRat listening, Chrome makes the passkey', async () => {
  const p = passkeys({ bridged: false });
  assert.equal(await p.nav.create({ publicKey: CREATE }), 'native create');
  assert.equal(p.sent.length, 0);
});

test('security keys, other kinds of key, conditional requests, hidden pages and aborted calls go to Chrome', async () => {
  const cases = [
    { publicKey: { ...CREATE, authenticatorSelection: { authenticatorAttachment: 'cross-platform' } } },
    { publicKey: { ...CREATE, pubKeyCredParams: [{ type: 'public-key', alg: -257 }] } },
    { publicKey: CREATE, mediation: 'conditional' },
    { publicKey: CREATE, signal: AbortSignal.abort('stop') },
    undefined,
    { challenge: bytes([1]) },
  ];
  for (const options of cases) {
    const p = passkeys();
    assert.equal(await p.nav.create(options), 'native create');
    assert.equal(p.sent.length, 0, 'the app was not asked');
  }
});

test('a page that is hidden does not ask for a new passkey', async () => {
  const p = passkeys();
  Object.defineProperty(p.doc, 'visibilityState', { get: () => 'hidden', configurable: true });
  assert.equal(await p.nav.create({ publicKey: CREATE }), 'native create');
  assert.equal(p.sent.length, 0);
});

test('a request with no ES256 key goes to Chrome, but one with no list of kinds is asked', async () => {
  const p = passkeys();
  assert.equal(await p.nav.create({ publicKey: { ...CREATE, pubKeyCredParams: [{ type: 'public-key', alg: -257 }] } }), 'native create');
  assert.equal(p.sent.length, 0);
  const q = passkeys();
  await q.nav.create({ publicKey: { ...CREATE, pubKeyCredParams: [] } });
  assert.equal(q.sent.length, 1, 'an empty list counts as allowing ES256');
});

test('a request that is missing parts of its options goes to Chrome, which says what is wrong', async () => {
  const p = passkeys();
  const { pubKeyCredParams, ...noKinds } = CREATE;
  assert.equal(await p.nav.create({ publicKey: noKinds }), 'native create');
  assert.equal(p.sent.length, 0);
  const q = passkeys();
  assert.equal(await q.nav.create({ publicKey: { ...CREATE, rp: undefined } }), 'native create');
});

test('the app gets the site from the relying party, the name from the user, and the passkeys already there', async () => {
  const p = passkeys();
  await p.nav.create({ publicKey: { ...CREATE, rp: { name: 'x' }, user: { id: bytes([9]), displayName: 'Only display' }, excludeCredentials: [{ id: bytes([4]) }] } });
  assert.deepEqual(plain(p.sent[0].passkey), { site: 'login.example', challenge: 'AQL6', account: 'CQ', username: 'Only display', credentials: ['BA'] });
  const q = passkeys();
  await q.nav.create({ publicKey: { ...CREATE, rp: { name: 'x' }, user: { id: bytes([9]) } } });
  assert.equal(q.sent[0].passkey.username, '', 'no name at all is an empty name');
});

test('a create that the page stops waiting for rejects with the page reason', async () => {
  const p = passkeys({ reply: () => new Promise(() => {}) });
  const stop = new AbortController();
  const waiting = p.nav.create({ publicKey: CREATE, signal: stop.signal });
  await settle();
  stop.abort(new Error('page stopped'));
  await assert.rejects(waiting, { message: 'page stopped' });
});

test('an assertion comes from PassRat when it is chosen, with the signature and user', async () => {
  const p = passkeys();
  const got = await p.nav.get({ publicKey: GET });
  assert.deepEqual(plain(p.sent), [{ action: 'passkeyGet', passkey: { site: 'login.example', challenge: 'Bw', credentials: ['AQI'] } }]);
  assert.equal(got.id, ID);
  assert.equal(got.type, 'public-key');
  assert.equal(text(got.response.userHandle), 'account');
  assert.equal(Buffer.from(got.response.signature).toString(), 'sig');
  assert.equal(Buffer.from(got.response.authenticatorData).toString(), 'auth');
  assert.equal(JSON.parse(text(got.response.clientDataJSON)).type, 'webauthn.create', 'the app answers with its own client data');
  assert.equal(got.toJSON().response.userHandle, b64('account'));
  assert.deepEqual(plain(got.getClientExtensionResults()), {});
  assert.equal(p.chromes.get.length, 0);
});

test('an assertion with no site or passkey list still goes to PassRat with the page host', async () => {
  const p = passkeys();
  await p.nav.get({ publicKey: { challenge: bytes([7]) } });
  assert.deepEqual(plain(p.sent[0].passkey), { site: 'login.example', challenge: 'Bw', credentials: [] });
});

test('an assertion refused by PassRat, or with no PassRat, goes to Chrome', async () => {
  const refused = passkeys({ reply: () => ({ ok: false, code: 'none' }) });
  assert.equal(await refused.nav.get({ publicKey: GET }), 'native get');
  assert.equal(refused.chromes.get.length, 1);
  const absent = passkeys({ bridged: false });
  assert.equal(await absent.nav.get({ publicKey: GET }), 'native get');
});

test('an assertion with no key options, an aborted page, or a hidden page goes to Chrome', async () => {
  const p = passkeys();
  assert.equal(await p.nav.get(), 'native get');
  assert.equal(await p.nav.get({}), 'native get');
  assert.equal(await p.nav.get({ publicKey: GET, signal: AbortSignal.abort('stop') }), 'native get');
  Object.defineProperty(p.doc, 'visibilityState', { get: () => 'hidden', configurable: true });
  assert.equal(await p.nav.get({ publicKey: GET }), 'native get');
  assert.equal(p.sent.length, 0);
});

test('an assertion that the page stops waiting for rejects with the page reason', async () => {
  const p = passkeys({ reply: () => new Promise(() => {}) });
  const stop = new AbortController();
  const waiting = p.nav.get({ publicKey: GET, signal: stop.signal });
  await settle();
  stop.abort(new Error('page stopped'));
  await assert.rejects(waiting, { message: 'page stopped' });
});

test('a login box offer waits for a pick, and then the chosen passkey signs in', async () => {
  const p = passkeys({ natives: { get: pending } });
  const stop = new AbortController();
  const waiting = p.nav.get({ mediation: 'conditional', signal: stop.signal, publicKey: { challenge: bytes([7]) } });
  await settle();
  assert.equal(p.sent.length, 0, 'nothing is asked until one is picked');
  assert.equal(p.chromes.get.length, 1, 'Chrome\'s own passkeys stay on offer');
  assert.equal(p.chromes.get[0].options.signal.aborted, false);
  assert.ok(p.win.passrat.offer, 'the login box made an offer');
  const reply = await p.win.passrat.offer.pick('k1');
  assert.equal(reply.ok, true);
  const got = await waiting;
  assert.equal(got.id, ID);
  assert.equal(p.chromes.get[0].options.signal.aborted, true, 'Chrome\'s own choice is taken away');
  assert.equal(p.win.passrat.offer, null, 'the offer is used up');
});

test('when the page stops a login box offer, both the offer and Chrome\'s own choice go away', async () => {
  const p = passkeys({ natives: { get: pending } });
  const stop = new AbortController();
  const waiting = p.nav.get({ mediation: 'conditional', signal: stop.signal, publicKey: { challenge: bytes([7]) } });
  await settle();
  stop.abort('page stopped');
  await assert.rejects(waiting, (error) => error === 'page stopped');
  assert.equal(p.win.passrat.offer, null);
});

test('a login box offer leaves Chrome\'s own passkeys when PassRat is not listening', async () => {
  const p = passkeys({ bridged: false, natives: { get: async () => 'native get' } });
  assert.equal(await p.nav.get({ mediation: 'conditional', publicKey: { challenge: bytes([7]) } }), 'native get');
  assert.equal(p.chromes.get.length, 1);
});

test('a login box offer that Chrome rejects before a pick rejects with that error', async () => {
  const refused = new Error('Chrome refused');
  const p = passkeys({ natives: { get: async () => { throw refused; } } });
  await assert.rejects(p.nav.get({ mediation: 'conditional', publicKey: { challenge: bytes([7]) } }), (error) => error === refused);
});

test('the passkey script does nothing where the browser has no passkeys, or inside a frame', async () => {
  const bare = page();
  bare.load('passkeys.js');
  assert.equal(bare.win.navigator.credentials, undefined);

  const outer = page({ body: '<iframe id=f></iframe>' });
  const frame = outer.doc.getElementById('f').contentWindow;
  const natives = credentials(frame);
  outer.load('passkeys.js', frame);
  assert.equal(await frame.navigator.credentials.create({ publicKey: CREATE }), 'native create');
  assert.equal(natives.create.length, 1, 'the frame keeps Chrome\'s own call');
});
