// Shows a key next to a login box when PassRat has a login for this exact site.
(() => {
  const TEXT = {
    noHost: 'Chrome can\'t reach PassRat. Open the PassRat app once, then restart Chrome.',
    noApp: 'Open the PassRat app, then try again.',
    notAllowed: 'Choose "Allow Page Filling…" from the PassRat menu first.',
    notApproved: 'Not filled, because it wasn\'t approved.',
    busy: 'Another login is waiting for your approval.',
    notReady: 'Approve this Mac in PassRat on your other Mac first.',
    notFound: 'That login is no longer in PassRat.',
    severalFields: 'More than one password box is open for this site, so nothing was filled.',
    embedded: 'This login box belongs to another website, so nothing was filled.',
    noBrowser: 'PassRat only fills Google Chrome itself.',
    refusedByPage: 'The page didn\'t take the password. Check the box and type it yourself.',
  };
  const send = (message) => chrome.runtime.sendMessage(message).catch(() => ({ ok: false, code: 'noHost' }));

  const usable = (el) => {
    const box = el.getBoundingClientRect(), style = getComputedStyle(el);
    return !el.disabled && !el.readOnly && box.width > 8 && box.height > 8 && style.visibility === 'visible' && style.opacity !== '0';
  };
  const inputs = (root) => [...root.querySelectorAll('input')].filter(usable);

  function fields() {
    const all = inputs(document);
    const password = all.find((el) => el.type === 'password' && el.autocomplete !== 'new-password');
    if (password) {
      const near = password.form ? inputs(password.form) : all;
      const username = near.slice(0, near.indexOf(password)).filter((el) => ['text', 'email', 'tel'].includes(el.type)).pop();
      return { password, username };
    }
    // Sites that ask for the username first and the password on the next step.
    const username = all.find((el) => ['text', 'email', 'tel'].includes(el.type)
      && (el.autocomplete.includes('username') || /user|login|identifier/i.test(`${el.name} ${el.id}`)));
    return { username };
  }

  function type(el, value) {
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(el, value);
    el.dispatchEvent(new Event('input', { bubbles: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
  }

  // The key, its list and its messages sit in a closed box that the page's own scripts can't read.
  const holder = document.createElement('div');
  holder.style.cssText = 'all:initial;position:fixed;z-index:2147483647;display:none';
  const root = holder.attachShadow({ mode: 'closed' });
  root.innerHTML = `<style>
    button{font:13px system-ui;border:0;cursor:pointer;color:#222;background:#fff}
    #key{width:24px;height:24px;border-radius:6px;box-shadow:0 0 0 1px #0003;padding:0}
    #key:hover,#list button:hover{background:#ffe9b0}
    #list,#note{position:absolute;right:0;top:30px;background:#fff;color:#222;border-radius:8px;box-shadow:0 4px 16px #0004;font:13px system-ui}
    #list button{display:block;width:100%;text-align:left;padding:8px 14px;white-space:nowrap;border-radius:8px}
    #note{padding:8px 12px;width:230px} [hidden]{display:none!important}
  </style><button id="key" title="Fill with PassRat" aria-label="Fill with PassRat">🔑</button><div id="list" hidden></div><div id="note" role="status" hidden></div>`;
  const key = root.getElementById('key'), list = root.getElementById('list'), note = root.getElementById('note');

  let logins = null, passkeys = [], target = null, timer = 0, slow = 0;

  function say(text) {
    note.textContent = text; note.hidden = !text; list.hidden = true;
    clearTimeout(timer);
    if (text) timer = setTimeout(() => { note.hidden = true; }, 8000);
  }

  async function fill(login) {
    list.hidden = true;
    const { username, password } = fields();
    if (username && login.username) type(username, login.username);
    if (!password) { if (!username) say('There is no login box on this page.'); return; }
    // Often it was approved earlier today, and nothing asks.
    slow = setTimeout(() => say('Approve with Touch ID.'), 700);
    const reply = await send({ action: 'fill', id: login.id });
    clearTimeout(slow);
    say(reply.ok ? '' : TEXT[reply.code] || 'Nothing was filled. Reload the page and try again.');
  }

  async function signIn(passkey) {
    list.hidden = true;
    say('Approve with Touch ID.');
    const reply = await globalThis.passrat.offer?.pick(passkey.id).catch(() => null);
    say(reply?.ok ? '' : 'Not signed in. Reload the page and try again.');
  }

  key.addEventListener('click', (event) => {
    if (!event.isTrusted) return; // only a real click, never one made by the page
    if (logins.length === 1 && !passkeys.length) { fill(logins[0]); return; }
    const keys = passkeys.map((passkey) => {
      const row = document.createElement('button');
      row.textContent = `${passkey.username || 'No username'} (passkey)`;
      row.addEventListener('click', (e) => { if (e.isTrusted) signIn(passkey); });
      return row;
    });
    list.replaceChildren(...keys, ...logins.map((login) => {
      const row = document.createElement('button');
      row.textContent = (login.username || 'No username') + (login.version ? ` (${login.version})` : '');
      row.addEventListener('click', (e) => { if (e.isTrusted) fill(login); });
      return row;
    }));
    note.hidden = true; list.hidden = !list.hidden;
  });
  document.addEventListener('click', (event) => { if (event.target !== holder) list.hidden = true; }, true);

  function place() {
    if (!target || !target.isConnected || !usable(target)) { holder.style.display = 'none'; return; }
    const box = target.getBoundingClientRect();
    holder.style.display = 'block';
    holder.style.left = `${box.right - 30}px`;
    holder.style.top = `${box.top + (box.height - 24) / 2}px`;
  }

  let offered = null;
  async function look(refresh) {
    const found = fields();
    target = found.password || found.username || null;
    const offer = globalThis.passrat?.offer ?? null;
    if (!offer) passkeys = [];
    if (target && (refresh || !logins || offer !== offered)) {
      logins = logins || []; offered = offer;
      const reply = await send({ action: 'match', passkey: offer?.passkey });
      if (reply?.ok) { logins = reply.logins || []; passkeys = globalThis.passrat?.offer === offer && reply.passkeys || []; }
    }
    if (!logins?.length && !passkeys.length) target = null;
    if (target && !holder.isConnected) document.documentElement.append(holder);
    place();
  }

  let waiting = 0;
  const soon = () => { if (!waiting) waiting = setTimeout(() => { waiting = 0; look(); }, 300); };
  new MutationObserver((changes) => { if (changes.some((c) => c.target !== holder)) soon(); })
    .observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['type', 'class', 'style', 'hidden', 'disabled'] });
  addEventListener('scroll', place, { capture: true, passive: true });
  addEventListener('resize', place, { passive: true });
  addEventListener('focus', () => look(true)); // picks up a login you just saved
  chrome.runtime.onMessage.addListener((message, sender) => { if (sender.id === chrome.runtime.id && message.login) fill(message.login); });
  if (globalThis.passrat) globalThis.passrat.look = () => look();
  look();
})();
