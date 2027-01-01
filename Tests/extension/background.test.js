const test = require('node:test'), assert = require('node:assert/strict'), vm = require('node:vm');
const { run, event, fakeChrome } = require('./helpers.js');

const PAGE = { id: 'ext-id', frameId: 0, origin: 'https://login.example', url: 'https://login.example/login' };
const POPUP = { id: 'ext-id', frameId: 0, url: 'chrome-extension://ext-id/popup.html' };
// Values made inside the vm context come from another realm, so they are copied before comparing.
const plain = (value) => structuredClone(value);
const flush = () => new Promise((resolve) => setImmediate(resolve));

/** The service worker with a made-up native host. Each port records what was posted and whether it was disconnected. */
function worker() {
  const chrome = fakeChrome(), ports = [], menus = [], tabMessages = [];
  chrome.runtime.connectNative = (host) => {
    const port = { host, posted: [], disconnected: 0, onMessage: event(), onDisconnect: event(), postMessage(m) { this.posted.push(m); }, disconnect() { this.disconnected++; } };
    ports.push(port);
    return port;
  };
  chrome.contextMenus.create = (item) => menus.push(item);
  chrome.tabs.sendMessage = (...args) => { tabMessages.push(args); return Promise.resolve(); };
  const context = vm.createContext({ chrome });
  run(context, 'background.js');
  return { chrome, ports, menus, tabMessages };
}

/** Sends a runtime message to the worker and collects the answer. */
async function ask(w, message, sender) {
  const answers = [];
  const keep = w.chrome.runtime.onMessage.fire(message, sender, (reply) => answers.push(reply))[0];
  await flush();
  return { keep, answers, port: w.ports.at(-1) };
}

test('a page question goes to the app with the page origin, and the reply goes back', async () => {
  const w = worker();
  const request = { action: 'match', id: 'x', passkey: undefined, username: 'u', fields: ['email'], mark: 'm', length: 12 };
  const { keep, answers, port } = await ask(w, request, PAGE);
  assert.equal(keep, true, 'stays open for the answer');
  assert.equal(port.host, 'com.thexssrat.passrat');
  assert.deepEqual(plain(port.posted), [{ action: 'match', site: 'https://login.example', id: 'x', passkey: undefined, username: 'u', fields: ['email'], mark: 'm', length: 12 }]);
  assert.deepEqual(answers, [], 'nothing answered before the app replies');
  port.onMessage.fire({ ok: true, logins: [] });
  await flush();
  assert.deepEqual(plain(answers), [{ ok: true, logins: [] }]);
  assert.equal(port.disconnected, 1, 'the port is closed after the answer');
});

test('the app not being there answers noHost, and an error from Chrome is read and not thrown', async () => {
  const w = worker();
  const { answers, port } = await ask(w, { action: 'fill', id: '1' }, PAGE);
  w.chrome.runtime.lastError = { message: 'Specified native messaging host not found.' };
  port.onDisconnect.fire();
  await flush();
  assert.deepEqual(plain(answers), [{ ok: false, code: 'noHost' }]);
});

test('messages from another extension, another action, or a frame inside the page are ignored', async () => {
  const w = worker();
  assert.equal((await ask(w, { action: 'match' }, { ...PAGE, id: 'other-ext' })).keep, undefined);
  assert.equal((await ask(w, { action: 'ping' }, PAGE)).keep, undefined);
  assert.equal((await ask(w, { action: 'match' }, { ...PAGE, frameId: 3 })).keep, undefined);
  assert.equal((await ask(w, { action: 'add' }, PAGE)).keep, undefined, 'only the popup may add a login');
  assert.equal(w.ports.length, 0, 'none of them reached the app');
});

test('the popup names the site itself and may ask for a login or add one', async () => {
  const w = worker();
  const list = await ask(w, { action: 'match', site: 'https://shop.example' }, POPUP);
  assert.equal(list.keep, true);
  assert.deepEqual(plain(list.port.posted[0]), { action: 'match', site: 'https://shop.example', id: undefined, passkey: undefined, username: undefined, fields: undefined, mark: undefined, length: undefined });
  const add = await ask(w, { action: 'add', site: 'https://shop.example' }, POPUP);
  assert.equal(add.keep, true);
  assert.equal(add.port.posted[0].site, 'https://shop.example');
});

test('the popup may not ask for passkeys or for the page fill and sign-up actions', async () => {
  const w = worker();
  assert.equal((await ask(w, { action: 'match', passkey: {} }, POPUP)).keep, undefined);
  for (const action of ['assign', 'create', 'register']) assert.equal((await ask(w, { action, site: 'https://x.example' }, POPUP)).keep, undefined, action);
  assert.equal(w.ports.length, 0);
});

test('sign-in codes are only for the popup, never for a page', async () => {
  const w = worker();
  for (const action of ['codes', 'code']) {
    assert.equal((await ask(w, { action, id: 'c1' }, PAGE)).keep, undefined, action);
    assert.equal(w.ports.length, 0, 'the app is not asked');
  }
  for (const action of ['codes', 'code']) {
    const { keep, port } = await ask(w, { action, id: 'c1' }, POPUP);
    assert.equal(keep, true, action);
    assert.equal(port.posted[0].action, action);
    assert.equal(port.posted[0].id, 'c1');
  }
});

test('a page gets a code only for its own site, and only the popup links one', async () => {
  const w = worker();
  const { keep, port } = await ask(w, { action: 'siteCode', id: 'c1', site: 'https://bank.example' }, PAGE);
  assert.equal(keep, true);
  assert.equal(port.posted[0].site, PAGE.origin, 'Chrome says which site it is, not the page');
  assert.equal((await ask(w, { action: 'siteCode' }, { ...PAGE, frameId: 3 })).keep, undefined);
  assert.equal((await ask(w, { action: 'siteCode', site: 'https://x.example' }, POPUP)).keep, undefined);
  assert.equal((await ask(w, { action: 'linkCode', id: 'c1' }, PAGE)).keep, undefined, 'a page can not link itself');
  assert.equal(w.ports.length, 1);
  assert.equal((await ask(w, { action: 'linkCode', id: 'c1', site: 'https://x.example' }, POPUP)).port.posted[0].site, 'https://x.example');
});

test('installing or starting the browser adds the three right-click items for web pages', () => {
  const w = worker();
  w.chrome.runtime.onInstalled.fire();
  assert.deepEqual(plain(w.menus.map((m) => m.id)), ['assign', 'create', 'register']);
  assert.deepEqual(plain(w.menus[0]), { id: 'assign', title: 'Generate password and assign to…', contexts: ['editable'], documentUrlPatterns: ['https://*/*', 'http://localhost/*', 'http://127.0.0.1/*'] });
  w.menus.length = 0;
  w.chrome.runtime.onStartup.fire();
  assert.equal(w.menus.length, 3);
});

test('a right-click item tells the page which one was picked, and whether the box is in a frame', () => {
  const w = worker();
  w.chrome.contextMenus.onClicked.fire({ menuItemId: 'create', frameId: 0 }, { id: 7 });
  w.chrome.contextMenus.onClicked.fire({ menuItemId: 'register', frameId: 4 }, { id: 7 });
  w.chrome.contextMenus.onClicked.fire({ menuItemId: 'elsewhere', frameId: 0 }, { id: 7 });
  w.chrome.contextMenus.onClicked.fire({ menuItemId: 'assign', frameId: 0 }, undefined);
  assert.deepEqual(plain(w.tabMessages), [
    [7, { menu: 'create', framed: false }, { frameId: 0 }],
    [7, { menu: 'register', framed: true }, { frameId: 0 }],
  ]);
});

test('an old page that cannot hear the menu does not break the worker', async () => {
  const w = worker();
  w.chrome.tabs.sendMessage = () => Promise.reject(new Error('Could not establish connection. Receiving end does not exist.'));
  assert.doesNotThrow(() => w.chrome.contextMenus.onClicked.fire({ menuItemId: 'assign', frameId: 0 }, { id: 3 }));
  await flush();
});
