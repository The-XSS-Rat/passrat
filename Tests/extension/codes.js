// Signs in on a made-up site with the extension, the program that Chrome starts and the real service behind it. Started by
// testInARealBrowser in Tests/PassRatTests/CodesViewTests.swift, which has the vault. Nothing here knows a code.
const { chromium } = require(process.env.PLAYWRIGHT || 'playwright-core');
const http = require('http'), fs = require('fs'), os = require('os'), path = require('path');
const ID = 'ohfjiaiiepdidgibfijgkmmdipomolhb', PORT = 47831, site = `http://localhost:${PORT}`;
const got = [];
const code = '<label for=k>Code from your authenticator app</label><input id=k name=otp inputmode=numeric maxlength=6><button>Verify</button>';
const PAGES = {
  '/login': '<form action=/second><input name=email type=email id=u><input type=password id=p><button id=go>Sign in</button></form>',
  '/second': `<form action=/in>${code}</form>`, '/pay': `<h1>Confirm your payment</h1><form action=/paid>${code}</form>`, '/in': '<h1 id=in>Signed in</h1>',
};
(async () => {
  const srv = http.createServer((q, r) => {
    const url = new URL(q.url, site); if (url.searchParams.has('otp')) got.push([url.pathname, url.searchParams.get('otp')]);
    r.setHeader('content-type', 'text/html'); r.end(`<!doctype html>${PAGES[url.pathname] || ''}`);
  });
  await new Promise((done) => srv.listen(PORT, 'localhost', done));
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'pr-code-')), ext = path.resolve(__dirname, '../../extension');
  fs.mkdirSync(path.join(work, 'NativeMessagingHosts'));
  fs.writeFileSync(path.join(work, 'NativeMessagingHosts/com.thexssrat.passrat.json'), JSON.stringify({ name: 'com.thexssrat.passrat', description: 'test', type: 'stdio', path: process.env.HOST, allowed_origins: [`chrome-extension://${ID}/`] }));
  const ctx = await chromium.launchPersistentContext(work, { executablePath: process.env.BROWSER, headless: false, viewport: { width: 900, height: 600 },
    args: ['--headless=new', `--disable-extensions-except=${ext}`, `--load-extension=${ext}`], ignoreDefaultArgs: ['--disable-extensions'] });
  let bad = 0; const ok = (name, pass, extra = '') => { if (!pass) bad++; console.log(pass ? 'PASS' : 'FAIL', name, pass ? '' : extra); };
  const shot = (page, name) => process.env.SHOTS && page.screenshot({ path: path.join(process.env.SHOTS, `${name}.png`) });
  try {
    const page = await ctx.newPage(), rest = (ms) => page.waitForTimeout(ms);
    const press = async (id) => { const b = await page.locator('#' + id).boundingBox(); await page.mouse.click(b.x + b.width - 18, b.y + b.height / 2); };
    const signIn = async () => { await page.goto(site + '/login'); await rest(1200); await press('p'); await rest(1200); await page.click('#go'); };

    await signIn(); await rest(2500);
    ok('asks for a code as usual before anything is linked', new URL(page.url()).pathname === '/second' && await page.inputValue('#k') === '', page.url());
    const pop = await ctx.newPage();
    await pop.addInitScript((url) => {
      const all = chrome.tabs.query.bind(chrome.tabs);
      chrome.tabs.query = async () => { const me = await chrome.tabs.getCurrent(); return [{ id: (await all({ index: me.index - 1 }))[0].id, url }]; };
    }, site + '/second');
    await pop.setViewportSize({ width: 300, height: 420 }); await pop.goto(`chrome-extension://${ID}/popup.html`); await rest(800);
    ok('the window of the extension lists the accounts', await pop.locator('#codes button').count() === 1);
    await pop.click('#codes button'); await pop.waitForSelector('#always'); await shot(pop, 'link');
    await pop.click('#always'); await rest(800);
    ok('links the account to the site', /From now on/.test(await pop.textContent('#said')), await pop.textContent('#said'));
    await pop.close();

    got.length = 0; await signIn();
    await page.waitForSelector('#in', { timeout: 8000 }).catch(() => {});
    ok('signs in without anyone typing or clicking for the code', new URL(page.url()).pathname === '/in' && got.length === 1 && /^\d{6}$/.test(got[0][1]), page.url() + JSON.stringify(got));

    got.length = 0; await page.goto(site + '/pay'); await rest(2500); await shot(page, 'pay');
    ok('a later question for a code waits for the person', !got.length && await page.inputValue('#k') === '');
    await press('k'); await rest(2000);
    ok('one click on the key fills it in, and does not send it', /^\d{6}$/.test(await page.inputValue('#k')) && !got.length, await page.inputValue('#k'));
  } catch (error) { bad++; console.log(error); }
  console.log('DONE', bad); await ctx.close(); srv.close(); fs.rmSync(work, { recursive: true, force: true }); process.exit(bad ? 1 : 0);
})();
