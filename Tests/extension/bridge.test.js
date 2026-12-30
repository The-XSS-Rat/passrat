const test = require('node:test'), assert = require('node:assert/strict');
const { page, fakeChrome } = require('./helpers.js');

const plain = (value) => structuredClone(value);
const ask = (win, question) => win.dispatchEvent(new win.CustomEvent('passrat-ask', { detail: typeof question === 'string' ? question : JSON.stringify(question) }));

/** A page with the bridge loaded, and a record of what it heard and answered for question n. */
function bridge({ reply = async () => ({ ok: true, passkey: { credential: 'Yy0x' } }), frame = false } = {}) {
  const p = page({ body: frame ? '<iframe id=f></iframe>' : '' });
  const sent = p.answer(reply);
  const look = [];
  p.load('bridge.js');
  p.win.passrat.look = () => look.push(true);
  const heard = (n) => { const seen = []; p.win.addEventListener(`passrat-heard-${n}`, () => seen.push(true)); return seen; };
  const answered = (n) => { const got = []; p.win.addEventListener(`passrat-answer-${n}`, (e) => got.push(JSON.parse(e.detail))); return got; };
  return { ...p, sent, look, heard, answered };
}

test('the bridge puts the offer on the page and answers a page question through the app', async () => {
  const b = bridge();
  const heard = b.heard('1'), answered = b.answered('1');
  ask(b.win, { n: '1', action: 'passkeyCreate', passkey: { site: 'login.example', challenge: 'AQ' } });
  assert.deepEqual(plain(heard), [true], 'the page is told the question was heard');
  await b.settle();
  assert.deepEqual(plain(b.sent), [{ action: 'passkeyCreate', passkey: { site: 'login.example', challenge: 'AQ' } }]);
  assert.deepEqual(plain(answered), [{ ok: true, passkey: { credential: 'Yy0x' } }]);
  assert.equal(b.win.passrat.offer, null, 'a question that is not quiet leaves no offer');
});

test('a reply that cannot be reached becomes ok false with code none', async () => {
  const b = bridge({ reply: async () => { throw new Error('gone'); } });
  const answered = b.answered('2');
  ask(b.win, { n: '2', action: 'passkeyGet', passkey: { site: 'login.example' } });
  await b.settle();
  assert.deepEqual(plain(answered), [{ ok: false, code: 'none' }]);
});

test('questions that are not passkey questions, not JSON, or refused by the page policy are dropped', async () => {
  const b = bridge();
  const seenPolicy = [];
  b.win.document.featurePolicy = { allowsFeature: (feature) => { seenPolicy.push(feature); return false; } };
  const heardA = b.heard('3'), heardB = b.heard('4'), heardC = b.heard('5');
  ask(b.win, 'not json');
  ask(b.win, { n: '4', action: 'fill', id: '1' });
  ask(b.win, { n: '3', action: 'passkeyGet', passkey: {} });
  ask(b.win, { n: '5', action: 'passkeyCreate', passkey: {} });
  await b.settle();
  assert.equal(heardA.length + heardB.length + heardC.length, 0);
  assert.deepEqual(plain(seenPolicy), ['publickey-credentials-get', 'publickey-credentials-create'], 'the page policy decides which feature is checked');
  assert.equal(b.sent.length, 0, 'nothing reached the app');
});

test('without a chrome runtime the bridge says nothing', () => {
  const p = page();
  p.win.chrome = {};
  p.load('bridge.js');
  const heard = []; p.win.addEventListener('passrat-heard-6', () => heard.push(true));
  ask(p.win, { n: '6', action: 'passkeyGet', passkey: {} });
  assert.deepEqual(heard, []);
});

test('a quiet question is only offered: the pick answers it, and a refusal keeps the offer', async () => {
  const replies = [{ ok: false, code: 'cancelled' }, { ok: true, passkey: { credential: 'Yy0x' } }];
  const b = bridge({ reply: async () => replies.shift() });
  const answered = b.answered('7');
  ask(b.win, { n: '7', action: 'passkeyGet', quiet: true, passkey: { site: 'login.example', credentials: [] } });
  await b.settle();
  assert.deepEqual(plain(answered), [], 'nothing answered until one is picked');
  assert.equal(b.look.length, 1, 'the login box is told to look again');
  assert.equal(b.sent.length, 0, 'the app is not asked yet');
  const offer = b.win.passrat.offer;
  assert.equal(offer.n, '7');
  assert.deepEqual(plain(offer.passkey), { site: 'login.example', credentials: [] });

  const refused = await offer.pick('k9');
  assert.deepEqual(plain(refused), { ok: false, code: 'cancelled' });
  assert.equal(b.win.passrat.offer, offer, 'a refused pick keeps the offer');
  assert.deepEqual(plain(b.sent[0]), { action: 'passkeyGet', passkey: { site: 'login.example', credentials: [] }, id: 'k9' });

  const picked = await offer.pick('k1');
  assert.deepEqual(plain(picked), { ok: true, passkey: { credential: 'Yy0x' } });
  assert.deepEqual(plain(answered), [{ ok: true, passkey: { credential: 'Yy0x' } }]);
  assert.equal(b.win.passrat.offer, null, 'a picked offer is gone');
});

test('a quiet offer is dropped when the page or the login box lets it go', async () => {
  const b = bridge();
  ask(b.win, { n: '8', action: 'passkeyGet', quiet: true, passkey: {} });
  ask(b.win, { n: '9', action: 'passkeyGet', quiet: true, passkey: {} });
  assert.equal(b.win.passrat.offer.n, '9', 'a newer offer replaces the older one');
  b.win.dispatchEvent(new b.win.CustomEvent('passrat-drop', { detail: '8' }));
  assert.equal(b.look.length, 2, 'the wrong number changes nothing');
  assert.equal(b.win.passrat.offer.n, '9');
  b.win.dispatchEvent(new b.win.CustomEvent('passrat-drop', { detail: '9' }));
  assert.equal(b.win.passrat.offer, null);
  assert.equal(b.look.length, 3, 'the login box is told to look again');
});

test('the bridge does nothing inside a frame', async () => {
  const b = bridge({ frame: true });
  const frame = b.doc.getElementById('f').contentWindow;
  const sentBefore = b.sent.length;
  frame.chrome = fakeChrome();
  b.load('bridge.js', frame);
  frame.dispatchEvent(new frame.CustomEvent('passrat-ask', { detail: JSON.stringify({ n: '10', action: 'passkeyGet', passkey: {} }) }));
  await b.settle();
  assert.equal(frame.passrat.offer, null, 'the frame still gets the empty offer');
  assert.equal(b.sent.length, sentBefore, 'no question reached the app');
});
