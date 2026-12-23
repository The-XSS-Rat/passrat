// Usage: BROWSER="/path/to/Google Chrome for Testing" PLAYWRIGHT=/path/to/playwright-core [HOST=/path/to/host] node Tests/extension/run.js
const { chromium } = require(process.env.PLAYWRIGHT || 'playwright-core');
const http = require('http'), fs = require('fs'), os = require('os'), path = require('path');
const ID = 'ohfjiaiiepdidgibfijgkmmdipomolhb';
const PAGES = {
  '/login': '<form><input name=email type=email id=u><input type=password id=p></form>',
  '/step': '<input id=u name=username autocomplete=username><div id=next></div>',
  '/signup': '<form><input name=email type=email><input type=password autocomplete=new-password id=p></form>',
  '/none': '<p>nothing</p><input name=q>',
  '/framed': '<iframe src="http://localhost:PORT/login" width=500 height=300></iframe>',
};
setTimeout(() => { console.log('TIMEOUT'); process.exit(2); }, 90000).unref();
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
  fs.writeFileSync(log, '');
  fs.mkdirSync(path.join(work, 'profile/NativeMessagingHosts'), { recursive: true });
  fs.writeFileSync(path.join(work, 'profile/NativeMessagingHosts/com.thexssrat.passrat.json'), JSON.stringify({
    name: 'com.thexssrat.passrat', description: 'test', type: 'stdio', path: process.env.HOST || path.join(__dirname, 'fake-host.js'), allowed_origins: [`chrome-extension://${ID}/`] }));
  const ext = path.resolve(__dirname, '../../extension');
  const ctx = await chromium.launchPersistentContext(path.join(work, 'profile'), {
    executablePath: process.env.BROWSER, headless: false, viewport: { width: 900, height: 600 },
    args: ['--headless=new', `--disable-extensions-except=${ext}`, `--load-extension=${ext}`],
    env: { ...process.env, HOST_LOG: log, HOST_SITE: site }, ignoreDefaultArgs: ['--disable-extensions'] });
  let bad = 0;
  const ok = (name, pass, extra = '') => { if (!pass) bad++; console.log(pass ? 'PASS' : 'FAIL', name, extra); };
  const page = await ctx.newPage(), rest = (ms) => page.waitForTimeout(ms);
  const asked = () => fs.readFileSync(log, 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse);
  const open = async (url) => { fs.writeFileSync(log, ''); await page.goto(url); await rest(1200); };
  const holder = () => page.evaluate(() => { const h = [...document.documentElement.children].find((e) => e.tagName === 'DIV'); return h ? { shown: h.style.display === 'block', open: !!h.shadowRoot } : null; });
  const button = async (id = 'p') => { const b = await page.locator('#' + id).boundingBox(); return [b.x + b.width - 18, b.y + b.height / 2]; };
  const val = (id) => page.locator('#' + id).inputValue();
  const shot = (name) => process.env.SHOTS && page.screenshot({ path: path.join(process.env.SHOTS, name + '.png') });

  await open(site + '/login');
  const h = await holder();
  ok('shows the key on the matching site', h?.shown && !h.open, JSON.stringify(h));
  await page.evaluate(() => { const d = [...document.documentElement.children].find((e) => e.tagName === 'DIV'); d.click(); d.dispatchEvent(new MouseEvent('click', { bubbles: true })); });
  await rest(300); ok('ignores clicks made by the page', !asked().some((a) => a.action === 'fill') && await val('u') === '');
  let [x, y] = await button();
  await page.mouse.click(x, y); await rest(200); await shot('list');
  await page.mouse.click(x - 20, y + 36); await rest(200); await shot('approve');
  await rest(900);
  const fill = asked().find((a) => a.action === 'fill');
  ok('fills the username and asks for the right login', await val('u') === 'approve' && fill?.id === '1' && fill?.site === site, JSON.stringify(fill));
  ok('tells the page the username changed', (await page.evaluate(() => window.ev)).includes('u'));
  await page.mouse.click(x, y); await rest(200); await page.mouse.click(x - 20, y + 68); await rest(1000); await shot('refused');
  ok('sends the second login when picked', asked().filter((a) => a.action === 'fill').pop()?.id === '2' && await val('u') === 'refuse');

  await open(other + '/login'); ok('shows nothing on another site', !(await holder())?.shown && asked()[0]?.site === other);
  await open(other + '/framed'); ok('shows nothing for a framed login', !(await holder())?.shown && asked().length === 0);
  await open(site + '/signup'); ok('shows nothing on a sign-up form', !(await holder())?.shown);
  await open(site + '/none'); ok('does not contact the app without a login box', asked().length === 0);
  await open(site + '/strict'); ok('works on a page with a strict security policy', (await holder())?.shown);
  await open(site + '/step'); ok('shows the key on a username step', (await holder())?.shown);
  [x, y] = await button('u'); await page.mouse.click(x, y); await rest(200); await page.mouse.click(x - 20, y + 36); await rest(400);
  ok('fills only the username there', await val('u') === 'approve' && !asked().some((a) => a.action === 'fill'));
  await page.evaluate(() => { document.getElementById('u').remove(); document.getElementById('next').innerHTML = '<input type=password id=p>'; }); await rest(900);
  [x, y] = await button(); await page.mouse.click(x, y); await rest(200); await page.mouse.click(x - 20, y + 36); await rest(900);
  ok('follows to the password step', asked().some((a) => a.action === 'fill' && a.id === '1'));

  await page.goto(`chrome-extension://${ID}/popup.html`); await rest(500);
  ok('popup asks for a login page first', /Open a login page/.test(await page.textContent('#note')));
  const reached = await page.evaluate((s) => chrome.runtime.sendMessage({ action: 'match', site: s }), site);
  ok('popup can list logins', reached.logins?.length === 2);
  console.log('DONE', bad); await ctx.close(); srv.close(); fs.rmSync(work, { recursive: true, force: true }); process.exit(bad ? 1 : 0);
})();
