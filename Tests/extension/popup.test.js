const test = require('node:test'), assert = require('node:assert/strict'), fs = require('node:fs'), path = require('node:path');
const { page, fakeChrome, settle } = require('./helpers.js');

const plain = (value) => structuredClone(value);
// The popup's own markup, without its head and script tag, as the browser shows it.
const HTML = fs.readFileSync(path.resolve(__dirname, '../../extension/popup.html'), 'utf8');
const BODY = HTML.slice(HTML.indexOf('<h1'), HTML.indexOf('<script'));
const LOGINS = [{ id: '1', username: 'approve' }, { id: '2', username: '', version: '2' }];
const LIVE = { id: 7, url: 'https://login.example/login' };

/** The popup on the given tab, with the app's answer and what the page is sent. */
async function popup({ tabs = [LIVE], match = () => ({ ok: true, logins: LOGINS }), tabSend = async () => undefined } = {}) {
  const chrome = fakeChrome();
  chrome.tabs.query = async () => tabs;
  const tabMessages = [];
  chrome.tabs.sendMessage = async (...args) => { tabMessages.push(args); return tabSend(...args); };
  const p = page({ url: 'chrome-extension://ext-id/popup.html', body: BODY, chrome });
  const sent = p.answer(match);
  let closed = 0;
  p.win.close = () => { closed++; };
  p.load('popup.js');
  await settle();
  return { ...p, sent, tabMessages, closed: () => closed, note: p.doc.getElementById('note'), logins: p.doc.getElementById('logins'), add: p.doc.getElementById('add') };
}

test('a tab without a web address asks for a login page first', async () => {
  for (const tabs of [[{ id: 7, url: 'chrome://settings' }], [{ id: 7 }]]) {
    const p = await popup({ tabs });
    assert.equal(p.note.textContent, 'Open a login page first.');
    assert.equal(p.sent.length, 0, 'the app is not asked');
    assert.equal(p.add.hidden, true);
  }
});

test('a login page shows its site, lists the logins, and the add button sends a new login to the app', async () => {
  const p = await popup();
  assert.equal(p.doc.getElementById('site').textContent, 'https://login.example');
  assert.deepEqual(plain(p.sent), [{ action: 'match', site: 'https://login.example' }]);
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
