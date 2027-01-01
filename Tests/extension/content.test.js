const test = require('node:test'), assert = require('node:assert/strict');
const { page } = require('./helpers.js');

const plain = (value) => structuredClone(value);
const LOGIN = '<form><input name=email type=email id=u><input type=password id=p></form>';
const LOGINS = [{ id: '1', username: 'approve' }, { id: '2', username: 'refuse' }];
const HIDDEN = 'The page moved or covered this, so nothing was filled. Click again.';

/** What the app says for a made-up vault: two logins for this site, and only login 1 is approved. */
function vault(message) {
  if (message.action === 'match') return { ok: true, logins: LOGINS, passkeys: [] };
  if (message.action === 'fill') return message.id === '1' ? { ok: true } : { ok: false, code: 'notApproved' };
  return { ok: false, code: 'none' };
}

/** Only the first login, so a click fills straight away. */
const one = (message) => (message.action === 'match' ? { ok: true, logins: LOGINS.slice(0, 1), passkeys: [] } : vault(message));

/** The content script on a page. Its key lives in a closed shadow root, which the spy in the helper keeps a handle on. */
function content({ url, body = LOGIN, reply = vault, passrat, bridged = false, setup } = {}) {
  const p = page({ url, body });
  setup?.(p);
  if (passrat) p.win.passrat = passrat;
  if (bridged) p.load('bridge.js');
  const sent = p.answer(reply);
  p.load('content.js');
  const [shadow] = p.roots;
  return {
    ...p, sent, shadow, holder: shadow.host, key: shadow.getElementById('key'), list: shadow.getElementById('list'), note: shadow.getElementById('note'),
    field: (id) => p.doc.getElementById(id),
  };
}

/** The page on screen: the script has looked at it and the app has answered. */
async function open(options) {
  const c = content(options);
  await c.settle();
  return c;
}

/** The person sees the element for long enough to count as a real click. */
function seen(c, el = c.key) {
  c.see(el, true);
  c.tick(400);
}

test('the key shows only where PassRat has a login for this site', async () => {
  const c = await open();
  assert.equal(c.holder.style.display, 'block');
  assert.deepEqual(plain(c.sent), [{ action: 'match', passkey: undefined }]);
});

test('a page without a login box gets no key and does not ask the app', async () => {
  const c = await open({ body: '<p>nothing</p><input name=q>' });
  assert.equal(c.holder.style.display, 'none');
  assert.equal(c.sent.length, 0);
});

test('a password box the page hides, disables or makes unreadable is not a login box', async () => {
  const body = '<input type=password id=a disabled><input type=password id=b readonly><input type=password id=c style="opacity:0">'
    + '<input type=password id=d style="visibility:hidden"><input type=password id=e style="display:none">'
    + '<input type=password id=g>';
  const c = await open({ body, setup: (p) => p.layout(p.doc.getElementById('g'), { w: 5 }) });
  assert.equal(c.sent.length, 0, 'every box is hidden, so nothing is asked');
  assert.equal(c.holder.style.display, 'none');
});

test('the key sits at the right of the password box, inside the page', async () => {
  const c = content();
  c.layout(c.field('p'), { x: 200, y: 50, w: 150, h: 30 });
  await c.settle();
  assert.equal(c.holder.style.left, '320px');
  assert.equal(c.holder.style.top, '53px');
  assert.equal(c.holder.style.getPropertyPriority('display'), 'important', 'the page cannot change the key\'s style');
  assert.equal(c.holder.shadowRoot, null, 'the key\'s box is closed to the page');
});

test('a click the page makes itself does nothing', async () => {
  const c = await open({ reply: one });
  seen(c);
  c.key.click();
  c.fire(c.key, 'click', { isTrusted: false });
  await c.settle();
  assert.equal(c.sent.filter((m) => m.action === 'fill').length, 0);
  assert.equal(c.field('u').value, '');
  assert.equal(c.list.hidden, true);
});

test('a real click on a key the person could not see for 400 ms is refused and says so', async () => {
  const c = await open();
  c.fire(c.key, 'click');
  assert.equal(c.note.textContent, HIDDEN, 'never seen');
  c.see(c.key, true);
  c.tick(100);
  c.fire(c.key, 'click');
  assert.equal(c.note.textContent, HIDDEN, 'seen for too short a time');
  c.tick(400);
  c.layout(c.holder, { x: 5 });
  c.fire(c.key, 'click');
  assert.equal(c.note.textContent, HIDDEN, 'the key moved since it was seen');
  assert.equal(c.sent.filter((m) => m.action === 'fill').length, 0);
});

test('a key that is seen for long enough and not moved fills the one login with a real click', async () => {
  const c = await open({ reply: one });
  const typed = [];
  c.doc.addEventListener('input', (e) => typed.push(e.target.id), true);
  seen(c);
  c.fire(c.key, 'click');
  await c.settle();
  assert.deepEqual(plain(c.sent.slice(1)), [{ action: 'fill', id: '1' }]);
  assert.equal(c.field('u').value, 'approve');
  assert.deepEqual(typed, ['u'], 'the page is told the username changed');
  assert.equal(c.note.hidden, true);
});

test('with two logins the key opens a list, and a real click on a row fills that login', async () => {
  const c = await open();
  seen(c);
  c.fire(c.key, 'click');
  assert.equal(c.list.hidden, false);
  assert.deepEqual(c.list.children.length, 2);
  assert.deepEqual([...c.list.children].map((b) => b.textContent), ['approve', 'refuse']);
  seen(c, c.list);
  c.fire(c.list.children[1], 'click', { isTrusted: false });
  await c.settle();
  assert.equal(c.sent.filter((m) => m.action === 'fill').length, 0, 'a row click from the page is ignored');
  c.fire(c.list.children[1], 'click');
  await c.settle();
  assert.deepEqual(plain(c.sent.filter((m) => m.action === 'fill')), [{ action: 'fill', id: '2' }]);
  assert.equal(c.field('u').value, 'refuse');
  assert.equal(c.note.textContent, 'Not filled, because it wasn\'t approved.');
});

test('a list row the person could not see is refused', async () => {
  const c = await open();
  seen(c);
  c.fire(c.key, 'click');
  c.fire(c.list.children[0], 'click');
  assert.equal(c.note.textContent, HIDDEN);
  assert.equal(c.sent.filter((m) => m.action === 'fill').length, 0);
});

test('the key toggles the list, and a click elsewhere on the page closes it', async () => {
  const c = await open();
  seen(c);
  c.fire(c.key, 'click');
  assert.equal(c.list.hidden, false);
  c.fire(c.key, 'click');
  assert.equal(c.list.hidden, true, 'the second click closes it');
  c.fire(c.key, 'click');
  c.holder.click();
  assert.equal(c.list.hidden, false, 'a click on the key itself keeps it open');
  c.field('u').click();
  assert.equal(c.list.hidden, true, 'a click on the page closes it');
});

test('a passkey offered in the login box is listed, and a real click signs in with it', async () => {
  const picked = [];
  const passrat = {
    offer: { n: '1', passkey: { site: 'login.example', challenge: 'AQ', credentials: [] }, pick: async (id) => { picked.push(id); return { ok: true }; } },
  };
  const reply = (m) => (m.action === 'match' ? { ok: true, logins: [], passkeys: m.passkey ? [{ id: 'k1', username: 'keyed' }] : [] } : { ok: false });
  const c = await open({ passrat, reply });
  seen(c);
  c.fire(c.key, 'click');
  assert.deepEqual([...c.list.children].map((b) => b.textContent), ['keyed (passkey)']);
  seen(c, c.list);
  c.fire(c.list.children[0], 'click');
  await c.settle();
  assert.deepEqual(picked, ['k1']);
  assert.equal(c.note.hidden, true, 'the signed-in message is cleared');
});

test('a passkey pick that fails, or an offer that has gone, says the login did not work', async () => {
  const reply = (m) => (m.action === 'match' ? { ok: true, logins: [], passkeys: [{ id: 'k1', username: 'keyed' }] } : { ok: false });
  const throwing = { offer: { n: '1', passkey: {}, pick: async () => { throw new Error('gone'); } } };
  const c = await open({ passrat: throwing, reply });
  seen(c);
  c.fire(c.key, 'click');
  seen(c, c.list);
  c.fire(c.list.children[0], 'click');
  await c.settle();
  assert.equal(c.note.textContent, 'Not signed in. Reload the page and try again.');

  const refused = { offer: { n: '2', passkey: {}, pick: async () => ({ ok: false, code: 'cancelled' }) } };
  const d = await open({ passrat: refused, reply });
  seen(d);
  d.fire(d.key, 'click');
  seen(d, d.list);
  d.fire(d.list.children[0], 'click');
  await d.settle();
  assert.equal(d.note.textContent, 'Not signed in. Reload the page and try again.');

  const gone = { offer: { n: '3', passkey: {}, pick: async () => ({ ok: true }) } };
  const e = await open({ passrat: gone, reply });
  seen(e);
  e.fire(e.key, 'click');
  e.win.passrat.offer = null;
  seen(e, e.list);
  e.fire(e.list.children[0], 'click');
  await e.settle();
  assert.equal(e.note.textContent, 'Not signed in. Reload the page and try again.', 'the offer is gone');
});

test('the fill messages say what the app answered, and an app that cannot be reached says so', async () => {
  const cases = [
    [{ ok: false, code: 'savedNotFilled' }, 'The new password is saved in PassRat, but the page didn\'t take it. Copy it from PassRat, under Logins.'],
    [{ ok: false, code: 'something-new' }, 'Nothing was filled. Reload the page and try again.'],
    [null, 'Chrome can\'t reach PassRat. Open the PassRat app once, then restart Chrome.'],
  ];
  for (const [answer, words] of cases) {
    const c = await open({
      reply: (m) => (m.action === 'match' ? one(m) : answer ?? Promise.reject(new Error('no host'))),
    });
    seen(c);
    c.fire(c.key, 'click');
    await c.settle();
    assert.equal(c.note.textContent, words, JSON.stringify(answer));
  }
});

test('a slow fill asks for Touch ID, and the prompt goes away once the app answers', async () => {
  let release;
  const held = new Promise((resolve) => { release = resolve; });
  const c = await open({ reply: (m) => (m.action === 'match' ? one(m) : held) });
  seen(c);
  c.fire(c.key, 'click');
  c.tick(699);
  assert.equal(c.note.hidden, true, 'not yet');
  c.tick(1);
  assert.equal(c.note.textContent, 'Approve with Touch ID.');
  release({ ok: true });
  await c.settle();
  c.tick(1000);
  assert.equal(c.note.hidden, true, 'the prompt is gone and stays gone');
});

test('a login from PassRat fills a page with no login box, and the message shows in the corner', async () => {
  const c = await open({ body: '<p>nothing</p>' });
  c.chrome.runtime.onMessage.fire({ login: LOGINS[0] }, { id: 'ext-id' });
  await c.settle();
  assert.equal(c.note.textContent, 'There is no login box on this page.');
  assert.equal(c.holder.style.display, 'block');
  assert.equal(c.holder.style.left, '984px', 'in the corner, since there is no box to point at');
  assert.equal(c.holder.style.top, '10px');
  c.tick(8000);
  assert.equal(c.note.hidden, true, 'it goes away by itself');
});

test('a login from PassRat fills the boxes it can, and only the app can make it do more', async () => {
  const c = await open();
  c.chrome.runtime.onMessage.fire({ login: LOGINS[0] }, { id: 'evil' });
  await c.settle();
  assert.equal(c.sent.filter((m) => m.action === 'fill').length, 0, 'a message from another extension is ignored');
  c.chrome.runtime.onMessage.fire({ login: LOGINS[0] }, { id: 'ext-id' });
  await c.settle();
  assert.equal(c.field('u').value, 'approve');
  c.chrome.runtime.onMessage.fire({ framed: true }, { id: 'ext-id' });
  assert.equal(c.note.textContent, 'This box belongs to another website, so nothing was filled.');
});

test('a password box on a step with only a username is found by its name or its autocomplete', async () => {
  const byHint = await open({ body: '<input id=u name=username autocomplete=username><div id=next></div>', reply: one });
  assert.equal(byHint.holder.style.display, 'block');
  const byName = await open({ body: '<input type=text id=login_name>', reply: one });
  assert.equal(byName.holder.style.display, 'block');
  seen(byHint);
  byHint.fire(byHint.key, 'click');
  await byHint.settle();
  assert.equal(byHint.field('u').value, 'approve', 'the username is typed');
  assert.equal(byHint.sent.filter((m) => m.action === 'fill').length, 0, 'there is no password box yet');
  assert.equal(byHint.note.hidden, true, 'nothing is said about it');
});

test('the password step appears after the username step, and the key moves to it', async () => {
  const c = await open({ body: '<input id=u name=username autocomplete=username><div id=next></div>' });
  c.field('u').remove();
  c.field('next').innerHTML = '<input type=password id=p>';
  c.layout(c.field('p'), { x: 200 });
  c.tick(300);
  await c.settle();
  assert.equal(c.holder.style.display, 'block');
  assert.equal(c.holder.style.left, '270px', 'right of the password box');
});

test('a password box in another form does not take the username from this form', async () => {
  const c = await open({ body: '<input name=email type=email id=u><form><input type=password id=p></form>', reply: one });
  seen(c);
  c.fire(c.key, 'click');
  await c.settle();
  assert.equal(c.field('u').value, '', 'the username is not in the same form');
  assert.deepEqual(plain(c.sent.filter((m) => m.action === 'fill')), [{ action: 'fill', id: '1' }]);
});

test('the page changing its boxes is noticed after a short wait, and several changes make one look', async () => {
  const c = await open({ body: '<p>nothing</p>' });
  assert.equal(c.sent.length, 0);
  c.doc.body.insertAdjacentHTML('beforeend', '<input type=password id=late>');
  c.doc.body.insertAdjacentHTML('beforeend', '<input type=password id=later>');
  await c.settle();
  assert.equal(c.sent.length, 0, 'not yet, the look waits a little');
  c.tick(300);
  await c.settle();
  assert.equal(c.sent.length, 1, 'one look for both changes');
  assert.equal(c.holder.style.display, 'block');
});

test('the key follows a scroll or resize, hides when its box is no longer usable, and lines its list up to the left', async () => {
  const c = await open();
  c.layout(c.field('p'), { x: 300 });
  c.win.dispatchEvent(new c.win.Event('scroll'));
  assert.equal(c.holder.style.left, '370px');
  c.layout(c.field('p'), { x: 10 });
  c.win.dispatchEvent(new c.win.Event('resize'));
  assert.equal(c.list.style.left, '0px', 'close to the left edge, the list opens to the right');
  c.layout(c.field('p'), { w: 5 });
  c.win.dispatchEvent(new c.win.Event('scroll'));
  assert.equal(c.holder.style.display, 'none');
});

test('focusing the page looks again, to pick up a login just saved', async () => {
  const c = await open();
  c.win.dispatchEvent(new c.win.Event('focus'));
  await c.settle();
  assert.equal(c.sent.filter((m) => m.action === 'match').length, 2);
});

test('an app that cannot be reached shows no key, even on a login box', async () => {
  const c = await open({ reply: () => ({ ok: false, code: 'noHost' }) });
  assert.equal(c.holder.style.display, 'none');
  seen(c);
  c.fire(c.key, 'click');
  assert.equal(c.sent.length, 1, 'nothing else is asked');
});

test('the key picks up a new login from the app when the page asks for it', async () => {
  const passrat = { offer: null };
  const c = await open({ passrat });
  assert.ok(c.win.passrat.look, 'the login box can ask for a look');
  const before = c.sent.length;
  c.win.passrat.offer = { n: '4', passkey: { site: 'login.example', challenge: 'AQ', credentials: [] }, pick: async () => ({ ok: true }) };
  c.win.passrat.look();
  await c.settle();
  assert.equal(c.sent.length, before + 1, 'a new offer asks the app once');
  assert.deepEqual(plain(c.sent.at(-1)), { action: 'match', passkey: { site: 'login.example', challenge: 'AQ', credentials: [] } });
});

test('the message stays up for eight seconds and then the key goes back to the login box', async () => {
  const c = await open({ reply: (m) => (m.action === 'match' ? one(m) : { ok: false, code: 'notApproved' }) });
  seen(c);
  c.fire(c.key, 'click');
  await c.settle();
  c.tick(7999);
  assert.equal(c.note.hidden, false);
  c.tick(1);
  assert.equal(c.note.hidden, true);
});

// Sign-in codes

/** Sends a code as the popup does, and gives the page's answer. */
function code(c, digits = '123456', site = 'https://login.example', id = 'ext-id') {
  let said;
  c.chrome.runtime.onMessage.fire({ code: digits, site }, { id }, (answer) => { said = answer; });
  return said;
}

test('a code goes in the box that asks for one', async () => {
  for (const box of ['<input id=x autocomplete="one-time-code">', '<input id=x name=otp>', '<input id=x type=tel placeholder="Verification code">', '<label for=x>6-digit code</label><input id=x>', '<input id=x type=number aria-label="Authenticator code">', '<input id=x type=password autocomplete=one-time-code>']) {
    const c = await open({ body: `<input name=q id=q>${box}<input type=password name=verify_password id=p>` });
    let told = 0;
    c.field('x').addEventListener('input', () => { told++; });
    assert.equal(code(c), true, box);
    assert.equal(c.field('x').value, '123456', box);
    assert.equal(told, 1, 'the page hears about it');
    assert.equal(c.field('q').value + c.field('p').value, '', 'nothing goes anywhere else');
  }
});

test('a code goes over one box for each digit', async () => {
  const c = await open({ body: '<input name=q id=q>' + '<input class=d maxlength=1>'.repeat(6) });
  assert.equal(code(c), true);
  assert.equal([...c.doc.querySelectorAll('.d')].map((el) => el.value).join(), '1,2,3,4,5,6');
  assert.equal(c.field('q').value, '');
});

test('without such a box, a code goes only in the empty box the person was in', async () => {
  const c = await open({ body: '<input name=q id=q><input type=password id=p>' });
  assert.equal(code(c), false);
  c.field('p').focus();
  assert.equal(code(c), false, 'never in a password box');
  c.field('q').focus();
  assert.equal(code(c), true);
  assert.equal(c.field('q').value, '123456');
  assert.equal(code(c, '999999'), false, 'and never over what is there');
  assert.equal(c.field('q').value, '123456');
});

test('a code never goes in a hidden box, on another site, or for another extension', async () => {
  const hidden = await open({ body: '<input id=x name=otp style="opacity:0">' });
  assert.equal(code(hidden), false);
  const c = await open({ body: '<input id=x name=otp>' });
  assert.equal(code(c, '123456', 'https://other.example'), false, 'the tab went on to another site');
  assert.equal(code(c, '123456', 'https://login.example', 'other-ext'), undefined);
  assert.equal(c.field('x').value, '');
});

// Codes for a site the person linked them to

const LINKED = [{ id: 'c1', title: 'Shop', account: 'rat@example.com', here: true }];
const ASKS = '<form id=f><label for=x>Authenticator code</label><input id=x maxlength=6><button id=go>Verify</button></form>';
const digits = (more) => ({ ok: true, digits: { now: '123456', seconds: 20, next: '654321', ...more } });
/** The app, with codes linked to this site. `auto` answers the page's own question, `picked` a click. */
const linked = ({ codes = LINKED, logins = [], auto = { ok: false, code: 'notFound' }, picked = digits() } = {}) => (m) => (m.action === 'match' ? { ok: true, logins, codes }
  : m.action === 'siteCode' ? (m.id ? picked : auto) : m.action === 'fill' ? { ok: true } : { ok: false });
const asks = (c) => c.sent.filter((m) => m.action === 'siteCode').map((m) => m.id);
/** Counts what the page sends, and stops jsdom from going there. */
function sends(c, form = c.field('f')) { const list = []; form?.addEventListener('submit', (e) => { e.preventDefault(); list.push(e.submitter?.id ?? null); }); return list; }

test('after the password, the code goes in and is sent without a click', async () => {
  const c = await open({ body: ASKS, reply: linked({ auto: digits() }) }), sent = sends(c);
  assert.deepEqual(asks(c), [undefined]);
  assert.equal(c.field('x').value, '123456');
  c.tick(999); assert.deepEqual(sent, [], 'the site may go on by itself first');
  c.tick(1); assert.deepEqual(sent, ['go']);
  c.fire(c.win, 'focus'); await c.settle();
  assert.equal(asks(c).length, 1, 'one box is asked about once');
});

test('it sends nothing when the site went on by itself, the box changed, or the button is off', async () => {
  const cases = { own: (c) => c.field('f').requestSubmit(), emptied: (c) => { c.field('x').value = ''; }, gone: (c) => c.field('x').remove(), hidden: (c) => { c.field('x').style.display = 'none'; }, off: (c) => { c.field('go').disabled = true; } };
  for (const [name, change] of Object.entries(cases)) {
    const c = await open({ body: ASKS, reply: linked({ auto: digits() }) }), sent = sends(c);
    change(c); const before = sent.length;
    c.tick(1000); assert.equal(sent.length, before, name);
  }
  const bare = await open({ body: '<form id=f><input id=x name=otp></form>', reply: linked({ auto: digits() }) }), sent = sends(bare);
  bare.tick(1000); assert.deepEqual(sent, [null], 'a form without a button');
  const loose = await open({ body: '<input id=x name=otp>', reply: linked({ auto: digits() }) });
  loose.tick(1000); assert.equal(loose.field('x').value, '123456');
});

test('without a password just before, the key waits for a click, and then the person sends it', async () => {
  const c = await open({ body: ASKS, reply: linked() }), sent = sends(c);
  assert.equal(c.field('x').value, ''); assert.equal(c.holder.style.display, 'block'); assert.equal(c.note.hidden, true);
  seen(c); c.fire(c.key, 'click'); await c.settle();
  assert.deepEqual(asks(c), [undefined, 'c1']); assert.equal(c.field('x').value, '123456');
  c.tick(5000); assert.deepEqual(sent, []);
});

test('a code that the site sent to the person is not filled in by itself', async () => {
  for (const words of ['We’ve sent a code to your phone', 'A code has been sent by SMS', 'We just texted you']) {
    const c = await open({ body: `<p>${words}</p>${ASKS}`, reply: linked({ auto: digits() }) });
    assert.deepEqual(asks(c), [], words); assert.equal(c.holder.style.display, 'block');
  }
});

test('a page where nothing is linked gets no key and asks for no code', async () => {
  const c = await open({ body: ASKS, reply: linked({ codes: undefined }) });
  const none = await open({ body: ASKS, reply: () => ({ ok: true, logins: [] }) });
  assert.deepEqual(asks(none), []); assert.equal(none.holder.style.display, 'none'); assert.ok(c);
  const box = await open({ body: '<input id=x>', reply: linked({ auto: digits() }) });
  box.field('x').focus(); box.fire(box.win, 'focus'); await box.settle();
  assert.deepEqual(asks(box), [], 'any other box is never guessed to be one');
});

test('with two accounts the person picks', async () => {
  const c = await open({ body: ASKS, reply: linked({ codes: [...LINKED, { id: 'c2', title: 'Alone', account: '' }] }) });
  seen(c); c.fire(c.key, 'click');
  const rows = [...c.list.children]; assert.deepEqual(rows.map((row) => row.textContent), ['Shop, rat@example.com', 'Alone']);
  seen(c, c.list); c.fire(rows[1], 'click', { isTrusted: false }); await c.settle(); assert.equal(asks(c).length, 1);
  c.fire(rows[1], 'click'); await c.settle(); assert.equal(asks(c).at(-1), 'c2');
});

test('it says why a clicked code did not go in', async () => {
  const cases = [[{ ok: false, code: 'notFound' }, 'PassRat no longer fills in this code here.'], [{ ok: false, code: 'notApproved' }, 'Not filled, because it wasn\'t approved.'], [undefined, 'Nothing was filled. Reload the page and try again.']];
  for (const [picked, words] of cases) {
    const reply = linked();
    const c = await open({ body: ASKS, reply: (m) => (m.action === 'siteCode' && m.id ? picked : reply(m)) });
    seen(c); c.fire(c.key, 'click'); await c.settle(); assert.equal(c.note.textContent, words);
  }
  let answer;
  const slow = await open({ body: ASKS, reply: (m) => (m.id ? new Promise((done) => { answer = done; }) : linked()(m)) });
  seen(slow); slow.fire(slow.key, 'click'); slow.tick(700); assert.equal(slow.note.textContent, 'Approve with Touch ID.');
  slow.field('x').remove(); answer(digits()); await slow.settle(); assert.match(slow.note.textContent, /box for the code is gone/);
});

test('a code that is almost over waits for the next one', async () => {
  const c = await open({ body: ASKS, reply: linked({ auto: digits({ seconds: 2 }) }) });
  assert.equal(c.field('x').value, ''); c.tick(2500); await c.settle(); assert.equal(c.field('x').value, '654321');
});

test('boxes for one digit each get the key next to the last one', async () => {
  const body = `<form>${[0, 1, 2, 3, 4, 5].map((n) => `<input id=d${n} maxlength=1 style="left:${n * 50}px">`).join('')}</form>`;
  const c = await open({ body, reply: linked({ auto: digits() }), setup: (p) => { for (let n = 0; n < 6; n++) p.layout(p.doc.getElementById(`d${n}`), { w: 40 }); } });
  assert.equal([0, 1, 2, 3, 4, 5].map((n) => c.field(`d${n}`).value).join(''), '123456'); assert.equal(c.holder.style.left, '296px');
});

test('a page that asks for both gets the code after the password, and the person signs in', async () => {
  const body = '<form id=f><input name=email type=email id=u><input type=password id=p><input id=x type=password autocomplete=one-time-code><button>Go</button></form>';
  const c = await open({ body, reply: linked({ logins: LOGINS.slice(0, 1), auto: digits() }) }), sent = sends(c);
  assert.deepEqual(asks(c), [], 'not before the password');
  seen(c); c.fire(c.key, 'click'); await c.settle();
  assert.deepEqual(asks(c), [undefined]); assert.equal(c.field('x').value, '123456');
  c.tick(5000); assert.deepEqual(sent, []);
});
