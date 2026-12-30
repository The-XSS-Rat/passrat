// Usage: BROWSER="/path/to/Google Chrome for Testing" PLAYWRIGHT=/path/to/playwright-core [HOST=/path/to/host] node Tests/extension/run.js
const { chromium } = require(process.env.PLAYWRIGHT || 'playwright-core');
const http = require('http'), fs = require('fs'), os = require('os'), path = require('path');
const ID = 'ohfjiaiiepdidgibfijgkmmdipomolhb';
const PAGES = {
  '/login': '<form><input name=email type=email id=u><input type=password id=p></form>',
  '/step': '<input id=u name=username autocomplete=username><div id=next></div>',
  '/signup': '<form><input name=email type=email><input type=password autocomplete=new-password id=p></form>',
  '/register': `<form id=f><input name=email type=email id=u><input name=first_name id=fn><label for=ln>Last name</label><input id=ln><input name=phone type=tel id=tel>
    <select name=country id=c><option value="">Pick<option value=NL>Netherlands<option value=BE>Belgium</select><input name=bday type=date autocomplete=bday id=b><input name=q id=q>
    <input name=city id=far style="position:absolute;left:-5000px"><div style="opacity:0"><input name=company id=ghost></div><input name=otp autocomplete=one-time-code id=otp>
    <input type=password id=p class=big autocomplete=new-password><input type=password id=p2><button>Sign up</button></form>`,
  '/change': '<form><input type=password name=current_password id=p0><input type=password name=new1 id=p><input type=password name=new2 id=p2><button>Save</button></form>',
  '/webauthn': '<input id=u name=username autocomplete="username webauthn">',
  '/code': '<label for=q>Search</label><input id=q><label for=k>Enter the 6-digit code</label><input id=k inputmode=numeric maxlength=6>',
  '/none': '<p>nothing</p><input name=q>',
  '/framed': '<iframe src="http://localhost:PORT/login" width=500 height=300></iframe>',
};
setTimeout(() => { console.log('TIMEOUT'); process.exit(2); }, 120000).unref();
(async () => {
  const srv = http.createServer((q, r) => {
    r.setHeader('content-type', 'text/html');
    if (q.url === '/strict') r.setHeader('content-security-policy', "default-src 'self'; script-src 'none'; style-src 'none'; require-trusted-types-for 'script'");
    const body = PAGES[q.url === '/strict' ? '/login' : q.url] || '';
    r.end(`<!doctype html><script>window.ev=[];addEventListener('input',e=>ev.push(e.target.id),true)</script>${body.replace('PORT', srv.address().port)}`);
  });
  await new Promise((r) => srv.listen(0, r));
  const port = srv.address().port, site = `http://localhost:${port}`, other = `http://127.0.0.1:${port}`;
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'pr-ext-')), log = path.join(work, 'log');
  const step = path.join(work, 'step'); fs.writeFileSync(step, '');
  fs.writeFileSync(log, '');
  fs.mkdirSync(path.join(work, 'profile/NativeMessagingHosts'), { recursive: true });
  fs.writeFileSync(path.join(work, 'profile/NativeMessagingHosts/com.thexssrat.passrat.json'), JSON.stringify({
    name: 'com.thexssrat.passrat', description: 'test', type: 'stdio', path: process.env.HOST || path.join(__dirname, 'fake-host.js'), allowed_origins: [`chrome-extension://${ID}/`] }));
  const ext = path.resolve(__dirname, '../../extension');
  const ctx = await chromium.launchPersistentContext(path.join(work, 'profile'), {
    executablePath: process.env.BROWSER, headless: false, viewport: { width: 900, height: 600 },
    args: ['--headless=new', `--disable-extensions-except=${ext}`, `--load-extension=${ext}`],
    env: { ...process.env, HOST_LOG: log, HOST_SITE: site, HOST_STEP: step }, ignoreDefaultArgs: ['--disable-extensions'] });
  let bad = 0; const say = (what) => fs.writeFileSync(step, what);
  const ok = (name, pass, extra = '') => { if (!pass) bad++; console.log(pass ? 'PASS' : 'FAIL', name, extra); };
  const page = await ctx.newPage(), rest = (ms) => page.waitForTimeout(ms);
  const asked = () => fs.readFileSync(log, 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse);
  const open = async (url) => { fs.writeFileSync(log, ''); await page.goto(url); await rest(1200); };
  const holder = () => page.evaluate(() => { const h = [...document.documentElement.children].find((e) => e.tagName === 'DIV'); return h ? { shown: h.style.display === 'block', open: !!h.shadowRoot } : null; });
  const button = async (id = 'p') => { const b = await page.locator('#' + id).boundingBox(); return [b.x + b.width - 18, b.y + b.height / 2]; };
  const side = (x) => x + 18 < 280 ? x + 20 : x - 20; // the list opens to the right near the left edge
  const val = (id) => page.locator('#' + id).inputValue();
  const shot = (name) => process.env.SHOTS && page.screenshot({ path: path.join(process.env.SHOTS, name + '.png') });

  await open(site + '/login');
  const h = await holder();
  ok('shows the key on the matching site', h?.shown && !h.open, JSON.stringify(h));
  await page.evaluate(() => { const d = [...document.documentElement.children].find((e) => e.tagName === 'DIV'); d.click(); d.dispatchEvent(new MouseEvent('click', { bubbles: true })); });
  await rest(300); ok('ignores clicks made by the page', !asked().some((a) => a.action === 'fill') && await val('u') === '');
  let [x, y] = await button();
  await page.mouse.click(x, y); await rest(200); await shot('list');
  await page.mouse.click(side(x), y + 36); await rest(200); await shot('approve');
  await rest(900);
  const fill = asked().find((a) => a.action === 'fill');
  ok('fills the username and asks for the right login', await val('u') === 'approve' && fill?.id === '1' && fill?.site === site, JSON.stringify(fill));
  ok('tells the page the username changed', (await page.evaluate(() => window.ev)).includes('u'));
  await page.mouse.click(x, y); await rest(200); await page.mouse.click(side(x), y + 68); await rest(1000); await shot('refused');
  ok('sends the second login when picked', asked().filter((a) => a.action === 'fill').pop()?.id === '2' && await val('u') === 'refuse');

  // A click must not count when the page hid the key, covered it or moved it at the last moment.
  const tricks = {
    'a cover that lets clicks through': () => { const c = document.createElement('div'); c.style.cssText = 'position:fixed;inset:0;z-index:2147483647;background:#fff;pointer-events:none'; document.documentElement.append(c); },
    'an invisible key': (h) => h.style.setProperty('opacity', '0', 'important'),
    'an invisible page': () => { document.documentElement.style.opacity = '0.01'; },
    'a key that was moved': (h) => h.style.setProperty('translate', '-200px 0', 'important'),
  };
  for (const [name, trick] of Object.entries(tricks)) {
    await open(site + '/login'); [x, y] = await button();
    await page.evaluate(`{ const h = [...document.documentElement.children].find((e) => e.tagName === 'DIV'); (${trick})(h); }`); await rest(700);
    if (name === 'a key that was moved') x -= 200;
    await page.mouse.click(x, y); await rest(200); await page.mouse.click(side(x), y + 36); await rest(700);
    ok(`fills nothing with ${name}`, !asked().some((a) => a.action === 'fill') && await val('u') === '');
  }
  await open(site + '/login'); [x, y] = await button();
  await page.mouse.click(x, y); await rest(200);
  await page.evaluate(tricks['a cover that lets clicks through']); await rest(400);
  await page.mouse.click(side(x), y + 36); await rest(700);
  ok('fills nothing when the list is covered', !asked().some((a) => a.action === 'fill'));

  await open(other + '/login'); ok('shows nothing on another site', !(await holder())?.shown && asked()[0]?.site === other);
  await open(other + '/framed'); ok('shows nothing for a framed login', !(await holder())?.shown && asked().length === 0);
  await open(site + '/signup'); ok('offers the details on a sign-up form', (await holder())?.shown);
  await open(site + '/none'); ok('does not contact the app without a login box', asked().length === 0);
  await open(site + '/strict'); ok('works on a page with a strict security policy', (await holder())?.shown);
  await open(site + '/step'); ok('shows the key on a username step', (await holder())?.shown);
  [x, y] = await button('u'); await page.mouse.click(x, y); await rest(200); await page.mouse.click(side(x), y + 36); await rest(400);
  ok('fills only the username there', await val('u') === 'approve' && !asked().some((a) => a.action === 'fill'));
  await page.evaluate(() => { document.getElementById('u').remove(); document.getElementById('next').innerHTML = '<input type=password id=p>'; }); await rest(900);
  [x, y] = await button(); await page.mouse.click(x, y); await rest(200); await page.mouse.click(side(x), y + 36); await rest(900);
  ok('follows to the password step', asked().some((a) => a.action === 'fill' && a.id === '1'));

  // Sign-up forms and the right-click menu. The menu itself is Chrome's, so the test sends what a click in it sends.
  const worker = ctx.serviceWorkers()[0] || await ctx.waitForEvent('serviceworker');
  ok('adds three items to the right-click menu', await worker.evaluate(async () => { for (const id of ['assign', 'create', 'register']) await chrome.contextMenus.update(id, { visible: true }); return true; }).catch((e) => { console.log(e.message); return false; }));
  const pick = (menu, framed) => worker.evaluate(async ([menu, framed]) => { const [tab] = await chrome.tabs.query({ active: true, currentWindow: true }); await chrome.tabs.sendMessage(tab.id, { menu, framed }, { frameId: 0 }); }, [menu, framed]);
  const right = async (id) => { const b = await page.locator('#' + id).boundingBox(); await page.mouse.click(b.x + 8, b.y + b.height / 2, { button: 'right' }); await page.keyboard.press('Escape'); };
  const did = (action) => asked().filter((a) => a.action === action);
  await open(other + '/register');
  ok('shows the key on a sign-up form without a saved login', (await holder())?.shown);
  [x, y] = await button('u'); await page.mouse.click(x, y); await rest(700); await shot('register');
  let sign_ = did('register')[0];
  ok('asks the app with the kinds of box the person can see', sign_?.site === other && sign_.fields.sort().join() === 'birthday,country,email,familyName,givenName,phone' && /^passrat-[0-9a-f]{32}$/.test(sign_.mark), JSON.stringify(sign_));
  ok('fills in the details', await val('u') === 'rat@example.com' && await val('fn') === 'Test' && await val('ln') === 'Rat' && await val('tel') === '+32 000 00 00' && await val('c') === 'BE' && await val('b') === '1990-12-31');
  ok('leaves hidden and other boxes empty', await val('far') === '' && await val('ghost') === '' && await val('q') === '' && await val('otp') === '');
  ok('takes its mark off the password boxes', await page.evaluate(() => document.getElementById('p').className === 'big' && !document.getElementById('p2').hasAttribute('class')));
  await open(other + '/register'); [x, y] = await button('u');
  await page.evaluate(tricks['a cover that lets clicks through']); await rest(500); await page.mouse.click(x, y); await rest(500);
  ok('does not ask when the key on a sign-up form is covered', !did('register').length);
  await open(other + '/register'); say('cancelled'); [x, y] = await button('u'); await page.mouse.click(x, y); await rest(600);
  ok('fills nothing after Cancel', await val('u') === '' && await val('fn') === ''); say('');
  const marked = () => page.evaluate(() => { window.got = []; new MutationObserver((c) => c.forEach((m) => { if (/passrat-/.test(m.target.className)) window.got.push(m.target.id); })).observe(document, { subtree: true, attributes: true, attributeFilter: ['class'] }); });
  await open(other + '/change'); ok('shows no key on a form to change a password', !(await holder())?.shown);
  await marked(); await right('p'); await pick('assign'); await rest(700); await shot('assign');
  ok('gives both new boxes the password, not the old one', did('assign').length === 1 && (await page.evaluate(() => window.got)).join() === 'p,p2', JSON.stringify([did('assign'), await page.evaluate(() => window.got)]));
  await open(other + '/register'); await page.locator('#u').fill('typed@example.com'); await right('p'); await pick('create'); await rest(700);
  ok('makes a new login with what was typed', did('create')[0]?.username === 'typed@example.com' && await val('u') === 'typed@example.com' && await val('fn') === '');
  await open(other + '/register'); await right('p'); await pick('create'); await rest(700); ok('puts no made-up name in the email box', did('create').length === 1 && await val('u') === '');
  await open(other + '/step'); await right('u'); await pick('create'); await rest(500); ok('needs a password box for a new password', !did('create').length && (await holder())?.shown);
  await pick('register', true); await rest(300); ok('does nothing in a framed page', !did('register').length);

  // Passkeys. Chrome's own answer is a virtual authenticator, so it is clear who answered.
  const cdp = await ctx.newCDPSession(page); await cdp.send('WebAuthn.enable');
  await cdp.send('WebAuthn.addVirtualAuthenticator', { options: { protocol: 'ctap2', transport: 'internal', hasResidentKey: true, hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true } });
  const make = (more = {}) => page.evaluate(async (more) => {
    const options = { challenge: new Uint8Array([1, 2, 250]), rp: { name: 'x' }, user: { id: new Uint8Array([9]), name: 'keyed', displayName: 'K' }, pubKeyCredParams: [{ type: 'public-key', alg: -7 }], extensions: { credProps: true }, ...more };
    try {
      const c = await navigator.credentials.create({ publicKey: options });
      return { id: c.id, real: c instanceof PublicKeyCredential && c.response instanceof AuthenticatorAttestationResponse, client: JSON.parse(new TextDecoder().decode(c.response.clientDataJSON)), alg: c.response.getPublicKeyAlgorithm(), props: c.getClientExtensionResults().credProps?.rk, json: JSON.parse(JSON.stringify(c)) };
    } catch (e) { return { error: e.name }; }
  }, more);
  const sign = (ids = []) => page.evaluate(async (ids) => {
    try {
      const c = await navigator.credentials.get({ publicKey: { challenge: new Uint8Array([7]), allowCredentials: ids.map((id) => ({ type: 'public-key', id: new Uint8Array(id) })) } });
      return { id: c.id, real: c instanceof PublicKeyCredential && c.response instanceof AuthenticatorAssertionResponse, user: new TextDecoder().decode(c.response.userHandle), json: JSON.parse(JSON.stringify(c)) };
    } catch (e) { return { error: e.name }; }
  }, ids);
  const OURS = Buffer.from('credential-1').toString('base64url');
  await open(site + '/none');
  let made = await make(); const told = asked().find((a) => a.action === 'passkeyCreate');
  ok('saves a new passkey in PassRat', made.id === OURS && made.real && made.alg === -7 && made.props === true && made.client.challenge === 'AQL6' && made.json.response.attestationObject, JSON.stringify(made).slice(0, 200));
  ok('Chrome says which site asks', told?.site === site && told.passkey.site === 'localhost' && told.passkey.username === 'keyed' && told.passkey.account === 'CQ', JSON.stringify(told));
  let got = await sign([[1, 2]]);
  ok('signs in with a passkey', got.id === OURS && got.real && got.user === 'account' && got.json.response.userHandle && asked().pop().passkey.credentials[0] === 'AQI', JSON.stringify(got).slice(0, 160));
  for (const [what, error] of [['cancel', 'NotAllowedError'], ['exists', 'InvalidStateError']]) { say(what); const out = await make(); ok(`tells the page: ${what}`, out.error === error, JSON.stringify(out)); }
  for (const what of ['none', 'another']) { say(what); const out = await make({ authenticatorSelection: { residentKey: 'required' } }); ok(`Chrome goes on by itself: ${what}`, out.id && out.id !== OURS, JSON.stringify(out).slice(0, 120)); }
  say('none'); got = await sign(); ok('Chrome signs in with its own passkey', got.id && got.id !== OURS, JSON.stringify(got).slice(0, 120)); say('');
  fs.writeFileSync(log, ''); made = await make({ authenticatorSelection: { authenticatorAttachment: 'cross-platform' }, timeout: 500 });
  ok('leaves security keys to Chrome', !asked().length && made.id !== OURS, JSON.stringify(made).slice(0, 80));
  made = await make({ pubKeyCredParams: [{ type: 'public-key', alg: -257 }], timeout: 500 }); ok('leaves other kinds of keys to Chrome', !asked().length && made.id !== OURS);
  ok('stops when the page stops', await page.evaluate(async () => { const c = new AbortController(); c.abort(); try { await navigator.credentials.get({ publicKey: { challenge: new Uint8Array([7]) }, signal: c.signal }); } catch (e) { return e.name; } }) === 'AbortError');
  await open(site + '/strict'); made = await make(); ok('passkeys work with a strict security policy', made.id === OURS, JSON.stringify(made).slice(0, 80));
  // In the login box, as sites do it when a page opens. Without an own passkey of Chrome's, which would answer by itself here.
  await cdp.send('WebAuthn.disable');
  await open(site + '/webauthn');
  await page.evaluate(() => { window.done = null; window.stop = new AbortController(); navigator.credentials.get({ mediation: 'conditional', signal: window.stop.signal, publicKey: { challenge: new Uint8Array([7]) } }).then((c) => { window.done = c.id; }, (e) => { window.done = e.name; }); });
  await rest(900);
  ok('offers passkeys in the login box, without asking anything yet', (await holder())?.shown && !asked().some((a) => a.action === 'passkeyGet') && await page.evaluate(() => window.done) === null);
  [x, y] = await button('u'); await page.mouse.click(x, y); await rest(200); await shot('passkey');
  await page.mouse.click(side(x), y + 36); await rest(900);
  ok('signs in from the login box', await page.evaluate(() => window.done) === OURS && asked().find((a) => a.action === 'passkeyGet')?.id === 'k1', String(await page.evaluate(() => window.done)));
  await open(site + '/webauthn');
  await page.evaluate(() => { window.done = null; window.stop = new AbortController(); navigator.credentials.get({ mediation: 'conditional', signal: window.stop.signal, publicKey: { challenge: new Uint8Array([7]) } }).catch((e) => { window.done = e.name; }); });
  await rest(600); await page.evaluate(() => window.stop.abort()); await rest(300);
  ok('a page can take the offer back', await page.evaluate(() => window.done) === 'AbortError');

  await page.goto(`chrome-extension://${ID}/popup.html`); await rest(500);
  ok('popup asks for a login page first', /Open a login page/.test(await page.textContent('#note')));
  const reached = await page.evaluate((s) => chrome.runtime.sendMessage({ action: 'match', site: s }), site);
  ok('popup can list logins', reached.logins?.length === 2);

  // Sign-in codes: the popup in a tab of its own, told that the page is the tab in front.
  ok('popup shows accounts without a page', await page.locator('#codes button').count() === 2);
  await open(site + '/code');
  const pop = await ctx.newPage();
  await pop.addInitScript((url) => {
    const all = chrome.tabs.query.bind(chrome.tabs);
    chrome.tabs.query = async () => { const me = await chrome.tabs.getCurrent(); return [{ id: (await all({ index: me.index - 1 }))[0].id, url }]; };
  }, site + '/code');
  await pop.goto(`chrome-extension://${ID}/popup.html`);
  await rest(500); if (process.env.SHOTS) { await pop.setViewportSize({ width: 280, height: 420 }); await pop.screenshot({ path: path.join(process.env.SHOTS, 'codes.png') }); }
  await pop.click('#codes button:nth-child(2)'); await rest(400);
  ok('says when a code was not approved', /wasn't approved/.test(await pop.textContent('#said')));
  await pop.click('#codes button:nth-child(1)'); await rest(400);
  if (process.env.SHOTS) await pop.screenshot({ path: path.join(process.env.SHOTS, 'code.png') });
  ok('shows the code', await pop.textContent('#digits') === '012 345' && await val('k') === '', await pop.textContent('#digits'));
  await pop.click('#put'); await rest(400);
  ok('fills the code in on the page', await val('k') === '012345' && await val('q') === '' && pop.isClosed(), await val('k'));
  console.log('DONE', bad); await ctx.close(); srv.close(); fs.rmSync(work, { recursive: true, force: true }); process.exit(bad ? 1 : 0);
})();
