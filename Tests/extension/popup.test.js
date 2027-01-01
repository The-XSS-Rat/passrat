const test = require('node:test'), assert = require('node:assert/strict'), fs = require('node:fs'), path = require('node:path');
const { page, fakeChrome, settle } = require('./helpers.js');

const plain = (value) => structuredClone(value);
// The popup's own markup, without its head and script tag, as the browser shows it.
const HTML = fs.readFileSync(path.resolve(__dirname, '../../extension/popup.html'), 'utf8');
const BODY = HTML.slice(HTML.indexOf('<h1'), HTML.indexOf('<script'));
const asked = (p) => p.sent.filter((m) => m.action !== 'codes');
const LOGINS = [{ id: '1', username: 'approve' }, { id: '2', username: '', version: '2' }];
const LIVE = { id: 7, url: 'https://login.example/login' };

/** The popup on the given tab, with the app's answer and what the page is sent. */
async function popup({ tabs = [LIVE], match = () => ({ ok: true, logins: LOGINS }), tabSend = async () => undefined, setup } = {}) {
  const chrome = fakeChrome();
  chrome.tabs.query = async () => tabs;
  const tabMessages = [];
  chrome.tabs.sendMessage = async (...args) => { tabMessages.push(args); return tabSend(...args); };
  const p = page({ url: 'chrome-extension://ext-id/popup.html', body: BODY, chrome });
  const sent = p.answer(match);
  let closed = 0;
  p.win.close = () => { closed++; };
  setup?.(p);
  p.load('popup.js');
  await settle();
  return { ...p, base: p, sent, tabMessages, closed: () => closed, note: p.doc.getElementById('note'), logins: p.doc.getElementById('logins'), add: p.doc.getElementById('add') };
}

test('a tab without a web address asks for a login page first', async () => {
  for (const tabs of [[{ id: 7, url: 'chrome://settings' }], [{ id: 7 }]]) {
    const p = await popup({ tabs });
    assert.equal(p.note.textContent, 'Open a login page first.');
    assert.equal(asked(p).length, 0, 'the app is not asked for logins');
    assert.equal(p.doc.getElementById('signin').hidden, true, 'nothing about sign-in codes without any');
    assert.equal(p.add.hidden, true);
  }
});

test('a login page shows its site, lists the logins, and the add button sends a new login to the app', async () => {
  const p = await popup();
  assert.equal(p.doc.getElementById('site').textContent, 'https://login.example');
  assert.deepEqual(plain(asked(p)), [{ action: 'match', site: 'https://login.example' }]);
  assert.equal(p.note.textContent, 'Pick a login to fill:');
  assert.deepEqual([...p.logins.children].map((b) => b.textContent), ['approve', 'No username (2)']);
  assert.equal(p.add.hidden, false);
  p.add.click();
  await settle();
  assert.deepEqual(plain(p.sent.at(-1)), { action: 'add', site: 'https://login.example' });
  assert.equal(p.closed(), 1, 'the popup closes once the entry box is open');
});

test('a site with no saved login says so, and an entry box that is already open says that', async () => {
  const p = await popup({ match: (m) => (m.action === 'match' ? { ok: true, logins: [] } : { ok: false }) });
  assert.equal(p.note.textContent, 'No login saved for this site.');
  assert.equal(p.logins.children.length, 0);
  p.add.click();
  await settle();
  assert.equal(p.note.textContent, 'An entry box is already open in PassRat.');
  assert.equal(p.closed(), 0, 'the popup stays open');
});

test('the app\'s answer is said in words, and an answer that is missing is still said', async () => {
  const cases = [
    [{ ok: false, code: 'badSite' }, 'PassRat only works on https pages.'],
    [{ ok: false, code: 'noApp' }, 'Open the PassRat app, then try again.'],
    [{ ok: false, code: 'noHost' }, 'Chrome can\'t reach PassRat. Open the PassRat app once, then restart Chrome.'],
    [undefined, 'Chrome can\'t reach PassRat. Open the PassRat app once, then restart Chrome.'],
  ];
  for (const [answer, words] of cases) {
    const p = await popup({ match: () => answer });
    assert.equal(p.note.textContent, words, JSON.stringify(answer));
    assert.equal(p.logins.children.length, 0);
    assert.equal(p.add.hidden, true, 'no adding without the app');
  }
});

test('a login row sends the login to the page and closes the popup', async () => {
  const p = await popup();
  p.logins.children[0].click();
  await settle();
  assert.deepEqual(plain(p.tabMessages), [[7, { login: LOGINS[0] }, { frameId: 0 }]]);
  assert.equal(p.closed(), 1);
});

test('a page that cannot hear the popup asks for a reload and stays open', async () => {
  const p = await popup({ tabSend: async () => { throw new Error('Could not establish connection. Receiving end does not exist.'); } });
  p.logins.children[1].click();
  await settle();
  assert.equal(p.note.textContent, 'Reload the page, then try again.');
  assert.equal(p.closed(), 0);
});

test('any other failure to send a login still closes the popup', async () => {
  const p = await popup({ tabSend: async () => { throw new Error('tab is gone'); } });
  p.logins.children[0].click();
  await settle();
  assert.equal(p.closed(), 1);
  assert.notEqual(p.note.textContent, 'Reload the page, then try again.');
});

// Sign-in codes

const CODES = [{ id: 'c1', title: 'Bank', account: 'rat' }, { id: 'c2', title: 'Login Example', account: 'me@example.com' }, { id: 'c3', title: 'Alone', account: '' }];
const DIGITS = { now: '123456', seconds: 12, next: '654321' };

/** The popup with accounts, a clock the test moves, and a made-up clipboard. */
async function withCodes({ tabs, codes = CODES, code = () => ({ ok: true, digits: DIGITS }), link, tabSend } = {}) {
  let now = 1_000_000;
  const p = await popup({ tabs, tabSend, match: (m) => (m.action === 'codes' ? { ok: true, codes } : m.action === 'code' ? code(m) : m.action === 'linkCode' ? link(m) : { ok: true, logins: [] }), setup: (page) => {
    page.win.Date.now = () => now;
    page.win.setInterval = (fn) => { page.beat = fn; return 1; };
    page.win.clearInterval = () => { page.beat = null; };
    page.copied = [];
    Object.defineProperty(page.win.navigator, 'clipboard', { value: { writeText: async (text) => { page.copied.push(text); } } });
  } });
  const el = (id) => p.doc.getElementById(id);
  return { ...p, el, rows: () => [...el('codes').children], later: (seconds) => { now += seconds * 1000; p.base.beat?.(); }, copied: p.base.copied,
    pick: async (n) => { el('codes').children[n].click(); await settle(); } };
}

test('the accounts are listed, the ones that look like this site first', async () => {
  const p = await withCodes();
  assert.equal(p.el('signin').hidden, false);
  assert.deepEqual(p.rows().map((row) => row.textContent), ['Login Exampleme@example.com', 'Bankrat', 'Alone']);
  assert.equal(p.el('find').hidden, true, 'a short list needs no search');
  assert.equal(p.el('shown').hidden, true, 'no code before one is picked');
});

test('a long list can be searched', async () => {
  const p = await withCodes({ codes: [...CODES, ...['a', 'b', 'c'].map((id) => ({ id, title: `Shop ${id}`, account: '' }))] });
  assert.equal(p.el('find').hidden, false);
  p.el('find').value = ' RAT ';
  p.el('find').oninput();
  assert.deepEqual(p.rows().map((row) => row.textContent), ['Bankrat']);
});

test('a picked account shows its code, counts down, goes on to the next one and then stops', async () => {
  const p = await withCodes();
  await p.pick(0);
  assert.deepEqual(plain(p.sent.at(-1)), { action: 'code', id: 'c2' });
  assert.equal(p.el('whose').textContent, 'Login Example, me@example.com');
  assert.equal(p.el('digits').textContent, '123 456');
  assert.equal(p.el('count').textContent, 'Changes in 12 seconds');
  p.later(11);
  assert.equal(p.el('count').textContent, 'Changes in 1 second');
  p.later(1);
  assert.equal(p.el('digits').textContent, '654 321');
  assert.equal(p.el('count').textContent, 'New code');
  await p.el('copy').onclick();
  assert.deepEqual(p.copied, ['654321'], 'what is copied is what is shown');
  assert.equal(p.el('copy').textContent, 'Copied');
  p.later(18);
  assert.equal(p.el('shown').hidden, true);
  assert.equal(p.el('said').textContent, 'Pick the account again for a new code.');
});

test('a code of eight digits is shown as it is, and an account without a name shows only its title', async () => {
  const p = await withCodes({ code: () => ({ ok: true, digits: { ...DIGITS, now: '12345678' } }) });
  await p.pick(2);
  assert.equal(p.el('digits').textContent, '12345678');
  assert.equal(p.el('whose').textContent, 'Alone');
});

test('filling in needs a second click that names the site, and goes to the page with that address', async () => {
  const p = await withCodes({ tabSend: async () => true });
  await p.pick(0);
  assert.equal(p.tabMessages.length, 0, 'picking an account alone fills in nothing');
  assert.equal(p.el('put').textContent, 'Fill in on login.example');
  await p.el('put').onclick();
  assert.deepEqual(plain(p.tabMessages), [[7, { code: '123456', site: 'https://login.example' }, { frameId: 0 }]]);
  assert.equal(p.closed(), 1);
});

test('a page without a box, or one that can\'t hear the popup, says what to do', async () => {
  for (const [tabSend, words] of [[async () => false, /no box for a code/], [async () => { throw new Error('gone'); }, /can't be filled in/]]) {
    const p = await withCodes({ tabSend });
    await p.pick(0);
    await p.el('put').onclick();
    assert.match(p.el('said').textContent, words);
    assert.equal(p.closed(), 0);
  }
});

test('codes also work where there is no web page, but nothing can be filled in there', async () => {
  const p = await withCodes({ tabs: [{ id: 7, url: 'chrome://settings' }] });
  assert.deepEqual(p.rows().map((row) => row.textContent), ['Bankrat', 'Login Exampleme@example.com', 'Alone']);
  await p.pick(0);
  assert.equal(p.el('digits').textContent, '123 456');
  assert.equal(p.el('put').hidden, true);
});

test('it says to use Touch ID only when that takes a moment, and why there is no code', async () => {
  let answer;
  const p = await withCodes({ code: () => new Promise((resolve) => { answer = resolve; }) });
  await p.pick(0);
  assert.equal(p.el('said').hidden, true);
  p.tick(500);
  assert.match(p.el('said').textContent, /Approve with Touch ID/);
  answer({ ok: false, code: 'notApproved' });
  await settle();
  assert.equal(p.el('said').textContent, 'Not shown, because it wasn\'t approved.');
  assert.equal(p.el('shown').hidden, true);
  await p.pick(0);
  answer(undefined);
  await settle();
  assert.match(p.el('said').textContent, /didn't answer/);
});

test('an account can be linked to the site, which then comes first', async () => {
  const answers = [{ ok: false, code: 'notApproved' }, { ok: false, code: 'busy' }, { ok: false, code: 'badSite' }, undefined, { ok: true }];
  const p = await withCodes({ codes: structuredClone(CODES), link: () => answers.shift() });
  assert.deepEqual(plain(p.sent.find((m) => m.action === 'codes')), { action: 'codes', site: 'https://login.example' });
  await p.pick(1);
  assert.equal(p.el('always').textContent, 'Always fill in on login.example…');
  for (const words of [/wasn't approved/, /waiting for your approval/, /only works on https/, /didn't answer/]) {
    await p.el('always').onclick();
    assert.match(p.el('said').textContent, words);
    assert.equal(p.el('always').hidden, false);
  }
  await p.el('always').onclick();
  assert.deepEqual(plain(p.sent.at(-1)), { action: 'linkCode', id: 'c1', site: 'https://login.example' });
  assert.match(p.el('said').textContent, /From now on PassRat fills in this code on login.example/);
  assert.equal(p.el('always').hidden, true);

  const again = await withCodes({ codes: CODES.map((code) => ({ ...code, here: code.id === 'c3' })) });
  assert.equal(again.rows()[0].textContent, 'Alone');
  await again.pick(0);
  assert.equal(again.el('always').hidden, true);
});
