const test = require('node:test'), assert = require('node:assert/strict');
const { page } = require('./helpers.js');

const plain = (value) => structuredClone(value);
const SIGN_UP = '<form id=f><input type=email id=u><input type=password id=p autocomplete=new-password><input type=password id=p2></form>';
const CHANGE = '<form><input type=password name=current_password id=p0><input type=password name=new1 id=p><input type=password name=new2 id=p2><button>Save</button></form>';
// Every kind of box the script knows, plus boxes it must leave alone.
const BIG = `<form id=f>
  <input name=email type=email id=u>
  <input name=first_name id=fn>
  <label for=ln>Last name</label><input id=ln>
  <input name=phone type=tel id=tel>
  <select name=country id=c><option value="">Pick<option value=NL>Netherlands<option value=BE>Belgium</select>
  <input name=bday type=date autocomplete=bday id=b>
  <input name=when type=date id=when>
  <input name=code type=tel id=code>
  <input name=q id=q>
  <input name=city id=far style="position:absolute;left:-5000px">
  <div style="opacity:0"><input name=company id=ghost></div>
  <input name=otp autocomplete=one-time-code id=otp>
  <input placeholder="Street address" id=street>
  <input aria-label="Company" id=co>
  <input type=password id=p class=big autocomplete=new-password>
  <input type=password id=p2>
  <button>Sign up</button></form>`;
const LOGINS = [{ id: '1', username: 'approve' }, { id: '2', username: 'refuse' }];
const INFO = { email: 'rat@example.com', username: 'rat', givenName: 'Test', familyName: 'Rat', phone: '+32 000 00 00', country: 'Belgium', birthday: '1990-12-31' };

/** The content script on a page, with the app's answers. Its key lives in a closed shadow root. */
function content({ url, body, reply, setup } = {}) {
  const p = page({ url, body });
  setup?.(p);
  const sent = p.answer(reply);
  p.load('content.js');
  const [shadow] = p.roots;
  return {
    ...p, sent, shadow, holder: shadow.host, key: shadow.getElementById('key'), list: shadow.getElementById('list'), note: shadow.getElementById('note'),
    field: (id) => p.doc.getElementById(id),
  };
}

async function open(options) {
  const c = content(options);
  await c.settle();
  return c;
}

/** The app's answers for a sign-up: the match finds the logins given, and registering gives the details asked for. */
function signUpApp({ logins = [], answer, onRegister } = {}) {
  return (m) => {
    if (m.action === 'match') return { ok: true, logins, passkeys: [] };
    if (m.action === 'register') {
      onRegister?.(m);
      return answer ?? {
        ok: true,
        details: Object.fromEntries((m.fields || []).filter((f) => INFO[f]).map((f) => [f, INFO[f]])),
        ...(m.mark ? { username: INFO.email } : {}),
      };
    }
    return answer ?? { ok: true };
  };
}

const seen = (c, el = c.key) => { c.see(el, true); c.tick(400); };
const rightClick = (c, el) => c.fire(c.win, 'contextmenu', { composedPath: () => [el] });
const menu = (c, id) => c.chrome.runtime.onMessage.fire({ menu: id, framed: false }, { id: 'ext-id' });
const sentOf = (c, action) => plain(c.sent.filter((m) => m.action === action));

test('a sign-up form asks for the details with the kinds of box the person can see, and fills them', async () => {
  const marks = [];
  const c = await open({
    body: BIG,
    reply: (m) => signUpApp({ onRegister: (r) => marks.push(r.mark, c.field('p').classList.contains(r.mark), c.field('p2').classList.contains(r.mark)) })(m),
  });
  assert.equal(c.holder.style.display, 'block', 'the key is shown on the sign-up form');
  seen(c);
  c.fire(c.key, 'click');
  await c.settle();
  const [register] = sentOf(c, 'register');
  assert.deepEqual(register.fields.slice().sort(), ['birthday', 'country', 'email', 'familyName', 'givenName', 'organization', 'phone', 'street']);
  assert.match(register.mark, /^passrat-[0-9a-f]{32}$/);
  assert.equal(register.username, undefined, 'nothing typed yet');
  assert.equal(register.length, undefined, 'the boxes have no length limit');
  assert.deepEqual(marks.slice(1), [true, true], 'both password boxes were marked while PassRat worked');
  assert.equal(c.field('u').value, 'rat@example.com');
  assert.equal(c.field('fn').value, 'Test');
  assert.equal(c.field('ln').value, 'Rat');
  assert.equal(c.field('tel').value, '+32 000 00 00');
  assert.equal(c.field('c').value, 'BE', 'the option is picked by its name');
  assert.equal(c.field('b').value, '1990-12-31');
  assert.equal(c.field('street').value, '', 'no detail for it');
  assert.equal(c.field('co').value, '');
  assert.equal(c.field('far').value, '', 'a box off the screen is left alone');
  assert.equal(c.field('ghost').value, '', 'a box the page made invisible is left alone');
  assert.equal(c.field('q').value, '');
  assert.equal(c.field('otp').value, '');
  assert.equal(c.field('p').className, 'big', 'the mark is taken off again, the page\'s own class stays');
  assert.equal(c.field('p2').hasAttribute('class'), false);
  assert.equal(c.note.textContent, 'Filled in, and the login is saved in PassRat. Check it, then sign up.');
});

test('cancelling PassRat\'s window fills nothing and clears the message', async () => {
  const c = await open({ body: SIGN_UP, reply: signUpApp({ answer: { ok: false, code: 'cancelled' } }) });
  seen(c);
  c.fire(c.key, 'click');
  await c.settle();
  assert.equal(sentOf(c, 'register').length, 1);
  assert.equal(c.field('u').value, '');
  assert.equal(c.note.hidden, true);
});

test('an app that could not save the login says why, and an unknown answer still says something', async () => {
  const saved = await open({ body: SIGN_UP, reply: signUpApp({ answer: { ok: false, code: 'notSaved' } }) });
  seen(saved);
  saved.fire(saved.key, 'click');
  await saved.settle();
  assert.equal(saved.note.textContent, 'PassRat couldn\'t save this, so nothing was filled.');

  const odd = await open({ body: SIGN_UP, reply: signUpApp({ answer: { ok: false, code: 'odd' } }) });
  seen(odd);
  odd.fire(odd.key, 'click');
  await odd.settle();
  assert.equal(odd.note.textContent, 'Nothing was filled. Reload the page and try again.');
});

test('a password change form gets no sign-up key, but a saved login still fills its current password', async () => {
  const none = await open({ body: CHANGE, reply: signUpApp() });
  assert.equal(none.holder.style.display, 'none');

  const one = await open({ body: CHANGE, reply: signUpApp({ logins: LOGINS.slice(0, 1) }) });
  seen(one);
  one.fire(one.key, 'click');
  await one.settle();
  assert.deepEqual(sentOf(one, 'fill'), [{ action: 'fill', id: '1' }]);
  assert.equal(sentOf(one, 'register').length, 0);
});

test('a single password box is a sign-up form only when the page says so', async () => {
  const form = '<form><input type=email id=u><input type=password id=p></form>';
  const signup = await open({ url: 'https://login.example/signup', body: form, reply: signUpApp() });
  assert.equal(signup.holder.style.display, 'block', 'the key is on the email box');
  assert.equal(signup.holder.style.left, '70px');
  seen(signup);
  signup.fire(signup.key, 'click');
  await signup.settle();
  const [register] = sentOf(signup, 'register');
  assert.deepEqual(register.fields, ['email']);
  assert.match(register.mark, /^passrat-/, 'the one password box is marked');
  assert.equal(signup.field('u').value, 'rat@example.com');

  const login = await open({ url: 'https://login.example/login', body: form, reply: signUpApp() });
  assert.equal(login.holder.style.display, 'none', 'no login saved, and no sign-up here');
});

test('a sign-up form with a saved login lists the login and a sign-up row', async () => {
  const c = await open({ body: SIGN_UP, reply: signUpApp({ logins: LOGINS.slice(0, 1) }) });
  seen(c);
  c.fire(c.key, 'click');
  assert.deepEqual([...c.list.children].map((b) => b.textContent), ['approve', 'Sign up with registration information…']);
  seen(c, c.list);
  c.fire(c.list.children[1], 'click');
  await c.settle();
  assert.equal(sentOf(c, 'register').length, 1);
  assert.equal(sentOf(c, 'fill').length, 0);
});

test('right-clicking a password box offers a new password for it and its neighbour, and says so', async () => {
  const marks = [];
  const c = await open({
    body: SIGN_UP, setup: (p) => p.layout(p.doc.getElementById('p'), { x: 200, w: 150 }),
    reply: (m) => {
      if (m.action === 'assign') marks.push(m.mark, c.field('p').classList.contains(m.mark), c.field('p2').classList.contains(m.mark));
      return m.action === 'assign' ? { ok: true } : signUpApp()(m);
    },
  });
  rightClick(c, c.field('p'));
  menu(c, 'assign');
  await c.settle();
  const [assign] = sentOf(c, 'assign');
  assert.match(assign.mark, /^passrat-/);
  assert.deepEqual(marks.slice(1), [true, true]);
  assert.equal(c.note.textContent, 'New password filled in and saved. Now save it on this site too.');
  assert.equal(c.holder.style.left, '320px', 'the message is next to the box that was clicked');
  c.tick(8000);
  assert.equal(c.note.hidden, true);
});

test('the length of the new password is the shortest limit of the boxes it goes in', async () => {
  const body = '<form><input type=email id=u><input type=password id=p maxlength=16><input type=password id=p2 maxlength=12></form>';
  const c = await open({ body, reply: signUpApp() });
  rightClick(c, c.field('p'));
  menu(c, 'assign');
  await c.settle();
  assert.equal(sentOf(c, 'assign')[0].length, 12);
});

test('a new login made from a typed email keeps that email, and PassRat\'s name only goes where there is a name box', async () => {
  const body = '<form><input type=email id=u><input type=text name=username id=n><input type=password id=p><input type=password id=p2></form>';
  const typed = await open({ body, reply: signUpApp() });
  typed.field('u').value = 'typed@example.com';
  rightClick(typed, typed.field('p'));
  menu(typed, 'create');
  await typed.settle();
  assert.deepEqual(sentOf(typed, 'create')[0].username, 'typed@example.com');
  assert.equal(typed.field('u').value, 'typed@example.com');
  assert.equal(typed.note.textContent, 'Filled in, and the login is saved in PassRat. Check it, then sign up.');

  const named = await open({ body, reply: (m) => (m.action === 'create' ? { ok: true, username: 'made-up-name' } : signUpApp()(m)) });
  rightClick(named, named.field('p'));
  menu(named, 'create');
  await named.settle();
  assert.equal(named.field('n').value, 'made-up-name', 'a name goes in the name box');
  assert.equal(named.field('u').value, '', 'and never in the email box');
});

test('a made-up name never goes in an email box', async () => {
  const body = '<form><input type=email id=u><input type=password id=p><input type=password id=p2></form>';
  const c = await open({ body, reply: (m) => (m.action === 'create' ? { ok: true, username: 'made-up-name' } : signUpApp()(m)) });
  rightClick(c, c.field('p'));
  menu(c, 'create');
  await c.settle();
  assert.equal(c.field('u').value, '');
});

test('the menu items say what is missing when there is no password box or nothing to fill', async () => {
  const noPassword = await open({ body: '<form><input type=email id=u></form>', reply: signUpApp() });
  rightClick(noPassword, noPassword.field('u'));
  menu(noPassword, 'assign');
  await noPassword.settle();
  assert.equal(noPassword.note.textContent, 'Go to the step with the password box first.');
  assert.equal(sentOf(noPassword, 'assign').length, 0);

  const empty = await open({ body: '<p>nothing</p>', reply: signUpApp() });
  menu(empty, 'register');
  await empty.settle();
  assert.equal(empty.note.textContent, 'There is nothing here that PassRat can fill in.');
});

test('a sign-up from the right-click on a form with no password box fills the details it can', async () => {
  const body = '<form><input type=email id=u><input name=first_name id=fn></form>';
  const c = await open({ body, reply: signUpApp() });
  rightClick(c, c.field('u'));
  menu(c, 'register');
  await c.settle();
  const [register] = sentOf(c, 'register');
  assert.equal(register.mark, undefined, 'nothing to mark');
  assert.deepEqual(register.fields.slice().sort(), ['email', 'givenName']);
  assert.equal(c.field('u').value, 'rat@example.com');
  assert.equal(c.field('fn').value, 'Test');
  assert.equal(c.note.textContent, 'Filled in. Check it before you go on.');
});

test('details never replace what is typed, and a select with no matching option is left alone', async () => {
  const body = '<form><input type=email id=u><input name=first_name id=fn value="Keep"><select id=c name=country><option value=NL>Netherlands<option value=BE>Belgium</select>'
    + '<input type=password id=p><input type=password id=p2></form>';
  const c = await open({
    body,
    reply: (m) => (m.action === 'register' ? { ok: true, details: { email: 'rat@example.com', givenName: 'Test', country: 'Atlantis' }, username: 'rat@example.com' } : signUpApp()(m)),
  });
  rightClick(c, c.field('p'));
  menu(c, 'register');
  await c.settle();
  assert.equal(c.field('fn').value, 'Keep');
  assert.equal(c.field('c').value, 'NL', 'no option matched, so the select keeps its first choice');
  assert.equal(c.field('u').value, 'rat@example.com');
});

test('a box the page hides while PassRat is working is not filled', async () => {
  const body = '<form><input type=email id=u><input type=password id=p><input type=password id=p2></form>';
  const c = await open({
    body,
    reply: (m) => (m.action === 'register' ? (c.field('u').style.display = 'none', { ok: true, details: { email: 'rat@example.com' }, username: 'rat@example.com' }) : signUpApp()(m)),
  });
  rightClick(c, c.field('p'));
  menu(c, 'register');
  await c.settle();
  assert.equal(c.field('u').value, '', 'hidden before the details came back');
});

test('focusing a password box of a sign-up form moves the key to it', async () => {
  const c = await open({ body: SIGN_UP, reply: signUpApp() });
  c.layout(c.field('p2'), { x: 300 });
  c.field('p2').dispatchEvent(new c.win.FocusEvent('focusin', { bubbles: true }));
  assert.equal(c.holder.style.left, '370px', 'the key moves to the box that has the focus');
});

test('a key pinned to a box after a right-click has nothing to fill in, and does nothing when clicked', async () => {
  const body = '<form><input name=email type=email id=u><input type=password id=p></form>';
  const c = await open({ body, reply: (m) => (m.action === 'assign' ? { ok: true } : signUpApp()(m)) });
  rightClick(c, c.field('p'));
  menu(c, 'assign');
  await c.settle();
  assert.equal(c.holder.style.display, 'block', 'the message is pinned to the box');
  seen(c);
  c.fire(c.key, 'click');
  await c.settle();
  assert.equal(c.list.hidden, true);
  assert.equal(sentOf(c, 'fill').length, 0);
  assert.equal(sentOf(c, 'register').length, 0);
});

test('a menu item the page did not ask for, and a right-click made by the page, change nothing', async () => {
  const c = await open({ body: SIGN_UP, reply: signUpApp() });
  c.fire(c.win, 'contextmenu', { isTrusted: false, composedPath: () => [c.field('p')] });
  menu(c, 'assign');
  await c.settle();
  assert.match(sentOf(c, 'assign')[0].mark, /^passrat-/, 'without a right-click the sign-up form picks the boxes');
  c.chrome.runtime.onMessage.fire({ menu: 'assign' }, { id: 'evil' });
  await c.settle();
  assert.equal(sentOf(c, 'assign').length, 1, 'a message from another extension is ignored');
});
