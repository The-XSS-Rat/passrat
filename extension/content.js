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
    embedded: 'This box belongs to another website, so nothing was filled.',
    noBrowser: 'PassRat only fills Google Chrome itself.',
    exists: 'PassRat already has a login with this username here. Choose "Generate password and assign to…" instead.',
    notSaved: 'PassRat couldn\'t save this, so nothing was filled.',
    savedNotFilled: 'The new password is saved in PassRat, but the page didn\'t take it. Copy it from PassRat, under Logins.',
    noField: 'Go to the step with the password box first.',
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
    const password = all.find((el) => el.type === 'password' && !['new-password', 'one-time-code'].includes(el.autocomplete));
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

  // What a box on a sign-up form is for. The names on the right are those of Registration.Kind in the app.
  const AUTO = { email: 'email', username: 'username', 'given-name': 'givenName', 'family-name': 'familyName', name: 'name', tel: 'phone', 'tel-national': 'phone', organization: 'organization',
    'street-address': 'street', 'address-line1': 'street', 'postal-code': 'postalCode', 'address-level2': 'city', 'address-level1': 'region', country: 'country', 'country-name': 'country', bday: 'birthday' };
  const WORDS = [['email', /e-?mail/], ['givenName', /first.?name|given.?name|fname|voornaam/], ['familyName', /last.?name|sur.?name|family.?name|lname|achternaam/], ['username', /user.?name|user.?id|nick.?name|handle|gebruikersnaam/],
    ['organization', /company|organi[sz]ation|bedrijf/], ['phone', /phone|mobile|telefoon|\bgsm\b/], ['postalCode', /zip|post.?(al)?.?code/], ['country', /country/], ['city', /\bcity|town\b|gemeente/], ['region', /\bstate\b|province|region/],
    ['street', /street|address.?(line)?.?1?\b|straat/], ['name', /full.?name|your.?name|^name\b/]];
  function kindOf(el) {
    if (el.tagName !== 'SELECT' && !['text', 'email', 'tel', 'date'].includes(el.type)) return null;
    const auto = AUTO[el.autocomplete.split(/\s+/).filter((word) => word !== 'webauthn').pop()];
    if (auto) return auto;
    // Any other hint, such as one-time-code or cc-number, says that it is something else.
    if (el.autocomplete && !['on', 'off'].includes(el.autocomplete)) return null;
    if (el.type === 'email') return 'email';
    const text = [el.name, el.id, el.placeholder, el.ariaLabel, ...[...(el.labels || [])].map((label) => label.textContent)].filter(Boolean).map((part) => part.trim().toLowerCase());
    const kind = WORDS.find(([, word]) => text.some((part) => word.test(part)))?.[0];
    if (el.type === 'date') return text.some((part) => /birth|\bdob\b|geboorte/.test(part)) ? 'birthday' : null;
    return kind || (el.type === 'tel' && !/code|otp|pin/.test(text.join(' ')) ? 'phone' : null);
  }
  // A page can hide boxes to get more than the person sees. Those outside the page or see-through don't count.
  const visible = (el) => {
    const box = el.getBoundingClientRect();
    return usable(el) && el.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true }) && box.right + scrollX > 0 && box.bottom + scrollY > 0;
  };
  const boxes = (scope) => [...scope.querySelectorAll('input, select')].filter(visible).map((el) => ({ el, kind: kindOf(el) })).filter((box) => box.kind);
  const isOld = (el) => el.autocomplete === 'current-password' || /current|old.?pass|huidig/i.test(`${el.name} ${el.id}`);
  const secrets = (scope) => [...scope.querySelectorAll('input')].filter((el) => el.type === 'password' && el.autocomplete !== 'one-time-code' && visible(el));

  /** The boxes for a new password: the one that was clicked and the ones after it, or else all but the one for the old password. */
  function newBoxes(scope, clicked) {
    const all = secrets(scope), at = all.indexOf(clicked);
    if (at >= 0) return [clicked, ...all.slice(at + 1).filter((el) => !isOld(el))].slice(0, 2);
    return all.filter((el, n) => !isOld(el) && !(all.length > 2 && n === 0)).slice(0, 2);
  }

  /** The sign-up form on this page, if it is clear that there is one. */
  function signUp() {
    for (const scope of new Set(inputs(document).filter((el) => el.type === 'password').map((el) => el.form || document))) {
      const all = secrets(scope), rest = boxes(scope);
      if (!all.length || !rest.length || all.some(isOld)) continue;
      const send = [...scope.querySelectorAll('button:not([type=button]), input[type=submit]')].map((el) => el.textContent || el.value).join(' ');
      const words = scope === document ? location.pathname : `${send} ${scope.getAttribute('action')} ${scope.id} ${location.pathname}`;
      if (all.length === 2 || all.some((el) => el.autocomplete === 'new-password') || /sign.?up|regist|create.{0,12}account|\bjoin\b/i.test(words)) return { scope, all: [...rest.map((box) => box.el), ...all] };
    }
    return null;
  }

  const CODE = /one.?time|\b(otp|totp|2fa|mfa)|two.?factor|(verif[a-z]*|authenticat[a-z]*|security|login|sign.?in|confirm[a-z]*|access|digit).{0,3}code|^code$|\bpasscode/;
  /** The box for a sign-in code, or one box for each digit. `guess` also takes the empty box the person is in. */
  function codeBoxes(length, guess) {
    const all = [...document.querySelectorAll('input')].filter((el) => ['text', 'tel', 'number', 'password'].includes(el.type) && visible(el));
    const words = (el) => [el.name, el.id, el.placeholder, el.ariaLabel, ...[...(el.labels || [])].map((label) => label.textContent)].filter(Boolean).map((part) => part.trim().toLowerCase());
    const single = all.filter((el) => el.maxLength === 1);
    if (single.length === length) return single;
    const whole = all.filter((el) => !single.includes(el) && el.autocomplete !== 'current-password' && el.autocomplete !== 'new-password');
    const found = whole.find((el) => el.autocomplete.split(/\s+/).includes('one-time-code')) || whole.find((el) => words(el).some((part) => CODE.test(part)))
      // The box the person was in, if there is nothing in it.
      || guess && whole.find((el) => el === document.activeElement && el.type !== 'password' && !el.value);
    return found ? [found] : [];
  }
  const askedFor = () => [6, 7, 8].map((length) => codeBoxes(length)).find((found) => found.length) || [];
  function fillCode(code, guess) {
    const into = codeBoxes(code.length, guess);
    if (into.length === 1) type(into[0], code); else into.forEach((el, n) => type(el, code[n]));
    return into;
  }
  // A code that was sent to the person is another one than PassRat makes.
  const wasSent = () => /(\bwe|['’]ve|\bhave|\bhas|\bwas|\bbeen|\bjust) (just )?(sent|texted|e-?mailed)\b/i.test(document.body.innerText ?? document.body.textContent);

  /** Does what Enter does, unless the site goes on by itself once the code is complete. */
  function goOn([el]) {
    const { form, value } = el;
    if (!form) return;
    let gone = false;
    form.addEventListener('submit', () => { gone = true; }, { capture: true, once: true });
    setTimeout(() => {
      if (gone || !el.isConnected || !visible(el) || el.value !== value) return;
      const button = [...form.elements].find((one) => one.type === 'submit');
      if (!button) form.requestSubmit(); else if (!button.disabled) button.click();
    }, 1000);
  }

  function put(el, value) {
    if (el.tagName !== 'SELECT') { type(el, value); return; }
    const same = (text) => text.trim().toLowerCase() === value.toLowerCase(), option = [...el.options].find((o) => same(o.value) || same(o.text));
    if (!option) return;
    el.value = option.value;
    for (const name of ['input', 'change']) el.dispatchEvent(new Event(name, { bubbles: true }));
  }

  // The key, its list and its messages sit in a closed box that the page's own scripts can't read.
  const holder = document.createElement('div');
  // Important, so the page's own style rules can't change it.
  const style = (values) => { for (const [name, value] of Object.entries(values)) holder.style.setProperty(name, value, 'important'); };
  style({ all: 'initial', position: 'fixed', 'z-index': '2147483647', display: 'none' });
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

  let logins = null, passkeys = [], codes = [], coding = false, asking = null, target = null, timer = 0, slow = 0, signing = null, reached = false, pinned = null, last = null, clicked = null, corner = false;

  // A click only counts on something the person could see. Chrome itself checks that nothing covers, fades or changes it.
  const seen = new Map();
  const eye = new IntersectionObserver((changes) => {
    for (const { target: el, isVisible } of changes) { if (!isVisible) seen.delete(el); else if (!seen.has(el)) seen.set(el, performance.now()); }
  }, { threshold: [0, 0.25, 0.5, 0.75, 1], trackVisibility: true, delay: 100 });
  eye.observe(key); eye.observe(list);
  let moved = 0;
  const clear = (el, ms) => {
    const now = performance.now(), box = holder.getBoundingClientRect();
    return seen.has(el) && now - seen.get(el) >= ms && now - moved >= ms && Math.abs(box.left - parseFloat(holder.style.left)) < 1 && Math.abs(box.top - parseFloat(holder.style.top)) < 1;
  };
  const HIDDEN = 'The page moved or covered this, so nothing was filled. Click again.';

  function say(text) {
    note.textContent = text; note.hidden = !text; list.hidden = true;
    clearTimeout(timer);
    // Next to the box it is about, also where there is no key.
    if (text && (pinned || !target)) { target = pinned; corner = !pinned; if (!holder.isConnected) document.documentElement.append(holder); place(); }
    timer = setTimeout(() => { note.hidden = true; pinned = null; corner = false; look(); }, text ? 8000 : 0);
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
    // Some sites ask for both on one page.
    if (reply.ok && codes.length && askedFor().length) enter();
  }

  /**
   * Fills in the sign-in code of an account that the person linked to this site. Without an account it is the step after the
   * password: the app gives the code once, or nothing, and then this says nothing either.
   */
  async function enter(code) {
    list.hidden = true;
    if (code) slow = setTimeout(() => say('Approve with Touch ID.'), 700);
    const reply = await send({ action: 'siteCode', id: code?.id });
    if (code) clearTimeout(slow);
    if (!reply?.ok) { if (code) say(reply?.code === 'notFound' ? 'PassRat no longer fills in this code here.' : TEXT[reply?.code] || 'Nothing was filled. Reload the page and try again.'); return; }
    let { now, seconds, next } = reply.digits;
    // This one would be too old by the time the site looks at it.
    if (seconds < 3) { await new Promise((done) => { setTimeout(done, seconds * 1000 + 500); }); now = next; }
    const into = fillCode(now);
    say(into.length ? '' : 'The box for the code is gone, so nothing was filled.');
    // A click can be for something else than signing in, so then the person sends it.
    if (into.length && !code && !fields().password) goOn(into);
  }

  async function signIn(passkey) {
    list.hidden = true;
    say('Approve with Touch ID.');
    const reply = await globalThis.passrat.offer?.pick(passkey.id).catch(() => null);
    say(reply?.ok ? '' : 'Not signed in. Reload the page and try again.');
  }

  /** Makes a password for this page, or fills in the person's details. PassRat's own window asks what it may do first. */
  async function make(action, el) {
    list.hidden = true;
    const scope = el?.form || document, all = boxes(scope), secret = newBoxes(scope, el);
    pinned = el?.isConnected ? el : null;
    if (action !== 'register' && !secret.length) { say(TEXT.noField); return; }
    if (!all.length && !secret.length) { say('There is nothing here that PassRat can fill in.'); return; }
    // Shows the app which password boxes are meant. It fills those itself.
    const mark = secret.length ? `passrat-${[...crypto.getRandomValues(new Uint8Array(16))].map((n) => n.toString(16).padStart(2, '0')).join('')}` : undefined;
    const lengths = secret.map((box) => box.maxLength).filter((n) => n > 0);
    // A made-up name never goes in the box for an email address.
    const where = (value) => (value.includes('@') && all.find((box) => box.kind === 'email') || all.find((box) => box.kind === 'username'))?.el;
    const known = all.find((box) => box.kind === 'username' && box.el.value) || all.find((box) => box.kind === 'email' && box.el.value);
    for (const box of secret) box.classList.add(mark);
    say('Go on in PassRat\'s window.');
    let reply;
    try {
      reply = await send({ action, username: known?.el.value, fields: [...new Set(all.map((box) => box.kind))], mark, length: lengths.length ? Math.min(...lengths) : undefined });
    } finally { for (const box of secret) { box.classList.remove(mark); if (!box.className) box.removeAttribute('class'); } }
    // Again, because the page had time to change what is visible.
    for (const { el: box, kind } of all) {
      const value = reply.details?.[kind];
      if (value && (box.tagName === 'SELECT' || !box.value.trim()) && visible(box)) put(box, value);
    }
    const user = reply.username && where(reply.username);
    if (user && visible(user) && user.value !== reply.username) put(user, reply.username);
    if (!reply.ok && reply.code !== 'cancelled') { say(TEXT[reply.code] || 'Nothing was filled. Reload the page and try again.'); return; }
    say(!reply.ok ? '' : !secret.length ? 'Filled in. Check it before you go on.' : action === 'assign' ? 'New password filled in and saved. Now save it on this site too.' : 'Filled in, and the login is saved in PassRat. Check it, then sign up.');
    look(true);
  }

  const picked = (go) => { if (clear(list, 0)) go(); else say(HIDDEN); };

  key.addEventListener('click', (event) => {
    if (!event.isTrusted) return; // only a real click, never one made by the page
    if (!clear(key, 400)) { say(HIDDEN); return; }
    if (coding) {
      if (codes.length === 1) { enter(codes[0]); return; }
      list.replaceChildren(...codes.map((code) => {
        const row = document.createElement('button');
        row.textContent = [code.title, code.account].filter(Boolean).join(', ');
        row.addEventListener('click', (e) => { if (e.isTrusted) picked(() => enter(code)); });
        return row;
      }));
      note.hidden = true; list.hidden = !list.hidden;
      return;
    }
    if (signing && !logins?.length && !passkeys.length) { make('register', target); return; }
    if (!logins?.length && !passkeys.length) return;
    if (logins.length === 1 && !passkeys.length && !signing) { fill(logins[0]); return; }
    const keys = passkeys.map((passkey) => {
      const row = document.createElement('button');
      row.textContent = `${passkey.username || 'No username'} (passkey)`;
      row.addEventListener('click', (e) => { if (e.isTrusted) picked(() => signIn(passkey)); });
      return row;
    });
    list.replaceChildren(...keys, ...logins.map((login) => {
      const row = document.createElement('button');
      row.textContent = (login.username || 'No username') + (login.version ? ` (${login.version})` : '');
      row.addEventListener('click', (e) => { if (e.isTrusted) picked(() => fill(login)); });
      return row;
    }));
    if (signing) {
      const row = document.createElement('button');
      row.textContent = 'Sign up with registration information…';
      row.addEventListener('click', (e) => { if (e.isTrusted) picked(() => make('register', target)); });
      list.append(row);
    }
    note.hidden = true; list.hidden = !list.hidden;
  });
  document.addEventListener('click', (event) => { if (event.target !== holder) list.hidden = true; }, true);

  function place() {
    if (corner) { style({ display: 'block', left: `${innerWidth - 40}px`, top: '10px' }); return; }
    if (!target || !target.isConnected || !usable(target)) { style({ display: 'none' }); return; }
    const box = target.getBoundingClientRect();
    // Next to a box for a single digit, which has no room for the key.
    const left = `${box.width < 90 ? box.right + 6 : box.right - 30}px`, top = `${box.top + (box.height - 24) / 2}px`;
    if (holder.style.left !== left || holder.style.top !== top) moved = performance.now();
    // Opens to the right where there is no room on the left.
    for (const el of [list, note]) { el.style.right = box.right < 280 ? 'auto' : '0'; el.style.left = box.right < 280 ? '0' : 'auto'; }
    style({ display: 'block', left, top });
  }

  let offered = null;
  /** Boxes that were looked at once. The app also gives only one code for each password. */
  const tried = new WeakSet();
  async function look(refresh) {
    const found = fields();
    signing = signUp();
    target = found.password || found.username || null;
    const offer = globalThis.passrat?.offer ?? null;
    if (!offer) passkeys = [];
    const asked = askedFor(), isNew = !!asked.length && asked[0] !== asking;
    asking = asked[0] ?? null;
    if ((target || signing || asking) && (refresh || !logins || offer !== offered || isNew)) {
      logins = logins || []; offered = offer;
      const reply = await send({ action: 'match', passkey: offer?.passkey });
      reached = !!reply?.ok;
      if (reply?.ok) { logins = reply.logins || []; codes = reply.codes || []; passkeys = globalThis.passrat?.offer === offer && reply.passkeys || []; }
    }
    if (!reached) signing = null;
    coding = reached && codes.length > 0 && asked.length > 0 && !found.password;
    if (coding) { signing = null; target = asked.at(-1); } else if (signing && (!target || !logins?.length && !passkeys.length)) target = signing.all.includes(last) ? last : signing.all[0];
    else if (!logins?.length && !passkeys.length) target = null;
    if (pinned) target = pinned;
    if (target && !holder.isConnected) document.documentElement.append(holder);
    place();
    if (coding && !tried.has(asked[0])) { tried.add(asked[0]); if (!wasSent()) enter(); }
  }

  let waiting = 0;
  const soon = () => { if (!waiting) waiting = setTimeout(() => { waiting = 0; look(); }, 300); };
  new MutationObserver((changes) => { if (changes.some((c) => c.target !== holder)) soon(); })
    .observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['type', 'class', 'style', 'hidden', 'disabled'] });
  addEventListener('scroll', place, { capture: true, passive: true });
  addEventListener('resize', place, { passive: true });
  addEventListener('focus', () => look(true)); // picks up a login you just saved
  chrome.runtime.onMessage.addListener((message, sender, respond) => {
    if (sender.id !== chrome.runtime.id) return;
    // From the extension's own window, for the site it named there.
    if (message.code) respond(message.site === location.origin && fillCode(message.code, true).length > 0);
    if (message.login) fill(message.login);
    if (message.framed) { pinned = null; say(TEXT.embedded); } else if (message.menu) make(message.menu, clicked);
  });
  // The box that Chrome's menu is about.
  addEventListener('contextmenu', (event) => { if (event.isTrusted) clicked = event.composedPath()[0]; }, true);
  addEventListener('focusin', (event) => { if (signing?.all.includes(event.target)) { last = event.target; look(); } }, true);
  if (globalThis.passrat) globalThis.passrat.look = () => look();
  look();
})();
