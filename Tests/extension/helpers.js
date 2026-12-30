// Shared harness for the extension unit tests. Each script is run from its own file in a vm context, with a made-up chrome API
// and a jsdom page. jsdom has no layout, so boxes, visibility, timers and IntersectionObserver are faked here.
const fs = require('node:fs'), path = require('node:path'), vm = require('node:vm'), { pathToFileURL } = require('node:url');
const { JSDOM } = require('jsdom');

const EXT = path.resolve(__dirname, '../../extension');

/** Runs one extension file. Its name is the file's own URL, so V8 coverage counts it. */
function run(context, name) {
  const file = path.join(EXT, name);
  new vm.Script(fs.readFileSync(file, 'utf8'), { filename: pathToFileURL(file).href }).runInContext(context);
}

/** A made-up event emitter, like chrome.runtime.onMessage. */
function event() {
  const fns = [];
  return { addListener: (fn) => fns.push(fn), fire: (...args) => fns.map((fn) => fn(...args)) };
}

/** A made-up chrome API. Tests replace the parts they use. */
function fakeChrome() {
  return {
    runtime: {
      id: 'ext-id',
      getURL: (file) => `chrome-extension://ext-id/${file}`,
      sendMessage: async () => undefined,
      connectNative: () => { throw new Error('no native host in this test'); },
      onMessage: event(), onInstalled: event(), onStartup: event(),
    },
    tabs: { query: async () => [], sendMessage: async () => undefined },
    contextMenus: { removeAll: (done) => done?.(), create() {}, onClicked: event() },
  };
}

/** Lets pending promises and jsdom's mutation observers finish. */
async function settle() {
  for (let i = 0; i < 5; i++) await new Promise((resolve) => setImmediate(resolve));
}

/** A jsdom page with fake time, fake layout and a spy on listeners and shadow roots. */
function page({ url = 'https://login.example/login', body = '', chrome = fakeChrome() } = {}) {
  const dom = new JSDOM(`<!doctype html><html><head></head><body>${body}</body></html>`, { url, runScripts: 'outside-only', pretendToBeVisual: true });
  const win = dom.window, doc = win.document, ctx = dom.getInternalVMContext();
  win.chrome = chrome;
  // Browsers reflect autocomplete on a select, jsdom does not. The script reads it for every box.
  Object.defineProperty(win.HTMLSelectElement.prototype, 'autocomplete', { get() { return this.getAttribute('autocomplete') ?? ''; }, set(value) { this.setAttribute('autocomplete', value); }, configurable: true });

  // Timers run only when tick() moves the clock on.
  let now = 0, lastId = 0, queue = [];
  win.setTimeout = (fn, ms = 0, ...args) => { const id = ++lastId; queue.push({ id, at: now + Number(ms), fn, args }); return id; };
  win.clearTimeout = (id) => { queue = queue.filter((t) => t.id !== id); };
  Object.defineProperty(win.performance, 'now', { value: () => now, configurable: true });

  // An element is 100x30 at its inline left and top, unless layout() says otherwise.
  const layouts = new WeakMap();
  win.Element.prototype.getBoundingClientRect = function () {
    // A box that is display: none has no size, as in a browser.
    const gone = (() => { for (let e = this; e; e = e.parentElement) if (e.style.display === 'none') return true; return false; })();
    const r = { x: parseFloat(this.style.left) || 0, y: parseFloat(this.style.top) || 0, w: gone ? 0 : 100, h: gone ? 0 : 30, ...layouts.get(this) };
    return { left: r.x, top: r.y, right: r.x + r.w, bottom: r.y + r.h, width: r.w, height: r.h };
  };
  win.getComputedStyle = (el) => {
    let visibility = 'visible';
    for (let e = el; e; e = e.parentElement) if (e.style.visibility) { visibility = e.style.visibility; break; }
    return { visibility, opacity: el.style.opacity || '1' };
  };
  win.Element.prototype.checkVisibility = function ({ checkOpacity, checkVisibilityCSS } = {}) {
    for (let el = this; el; el = el.parentElement) if (el.style.display === 'none' || (checkOpacity && el.style.opacity === '0')) return false;
    return !checkVisibilityCSS || win.getComputedStyle(this).visibility === 'visible';
  };

  // A test says what the observer saw with see().
  const observers = [];
  win.IntersectionObserver = class {
    constructor(callback) { this.callback = callback; this.targets = []; observers.push(this); }
    observe(el) { this.targets.push(el); }
    unobserve() {}
    disconnect() {}
  };

  // Records every listener and every shadow root the scripts make, so a test can call them with a made-up event.
  const added = [], roots = [];
  const listen = win.EventTarget.prototype.addEventListener, attach = win.Element.prototype.attachShadow;
  // A bare addEventListener call inside a script passes the context global, which is the window.
  win.EventTarget.prototype.addEventListener = function (type, fn, options) {
    const target = this instanceof win.EventTarget ? this : win;
    added.push({ target, type, fn });
    return listen.call(target, type, fn, options);
  };
  win.Element.prototype.attachShadow = function (init) { const root = attach.call(this, init); roots.push(root); return root; };

  return {
    win, doc, ctx, chrome, observers, roots,
    load(name, context = ctx) { run(context, name); },
    settle,
    tick(ms) {
      const end = now + ms;
      for (let next; (next = queue.filter((t) => t.at <= end).sort((a, b) => a.at - b.at || a.id - b.id)[0]);) {
        queue = queue.filter((t) => t !== next);
        now = next.at;
        next.fn(...next.args);
      }
      now = end;
    },
    pending: () => queue.length,
    /** Answers every message the scripts send to the app. Returns the list of what they sent. */
    answer(respond = () => ({ ok: false })) {
      const sent = [];
      chrome.runtime.sendMessage = async (message) => { sent.push(message); return respond(message); };
      return sent;
    },
    layout(el, rect) { layouts.set(el, { ...layouts.get(el), ...rect }); },
    /** Tells the observers that an element is, or is not, on screen. */
    see(el, isVisible) { for (const io of observers) if (io.targets.includes(el)) io.callback([{ target: el, isVisible }]); },
    listeners: (target, type) => added.filter((l) => l.target === target && l.type === type).map((l) => l.fn),
    /** Calls the listeners a script registered, with a made-up event. Trusted unless the test says otherwise. */
    fire(target, type, extra = {}) {
      const e = { type, target, currentTarget: target, isTrusted: true, composedPath: () => [target], preventDefault() {}, ...extra };
      for (const fn of added.filter((l) => l.target === target && l.type === type).map((l) => l.fn)) fn.call(target, e);
      return e;
    },
  };
}

/** Passkey stand-ins for navigator.credentials, installed before passkeys.js is loaded. */
function credentials(win, { create = async () => 'native create', get = async () => 'native get' } = {}) {
  const natives = { create: [], get: [] };
  win.CredentialsContainer = function CredentialsContainer() {};
  win.CredentialsContainer.prototype.create = function (options) { natives.create.push({ self: this, options }); return create.call(this, options, natives); };
  win.CredentialsContainer.prototype.get = function (options) { natives.get.push({ self: this, options }); return get.call(this, options, natives); };
  win.PublicKeyCredential = function PublicKeyCredential() {};
  win.AuthenticatorAttestationResponse = function AuthenticatorAttestationResponse() {};
  win.AuthenticatorAssertionResponse = function AuthenticatorAssertionResponse() {};
  win.navigator.credentials = new win.CredentialsContainer();
  return natives;
}

module.exports = { run, event, fakeChrome, page, settle, credentials };
