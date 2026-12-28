// Same engine and layout as Claude's desktop app: an app page with a separate browser pane inside the window.
const { app, BaseWindow, WebContentsView } = require('electron');
const http = require('http'), fs = require('fs'), path = require('path');
const { fill } = require(process.env.ADDON);
app.setPath('userData', process.env.PROFILE);
let bad = 0;
setTimeout(() => { console.log('TIMEOUT'); app.exit(2); }, 90000);
app.whenReady().then(async () => {
  const srv = http.createServer((q, r) => { r.setHeader('content-type', 'text/html');
    r.end(fs.readFileSync(path.join(__dirname, 'pages', path.basename(q.url))).toString().replace('PORT', srv.address().port)); });
  await new Promise(r => srv.listen(0, r));
  const port = srv.address().port, site = `http://localhost:${port}`, other = `http://127.0.0.1:${port}`;
  const win = new BaseWindow({ width: 900, height: 600, show: false });
  const shell = new WebContentsView(), pane = new WebContentsView();
  win.contentView.addChildView(shell); win.contentView.addChildView(pane);
  shell.setBounds({ x: 0, y: 0, width: 300, height: 600 }); pane.setBounds({ x: 300, y: 0, width: 600, height: 600 });
  shell.webContents.loadURL('data:text/html,<h1>App shell</h1>'); win.showInactive();
  const pw = 'made-up "é" \\ NOTREAL-7';
  const t = async (name, url, want, check, marks) => {
    await pane.webContents.loadURL(url); await new Promise(r => setTimeout(r, 400));
    const t0 = Date.now(); 
    // The extension puts the class on after the page is there, so the browser has to notice the change.
    if (marks) await pane.webContents.executeJavaScript(`${JSON.stringify(marks)}.forEach((id) => document.getElementById(id).classList.add('passrat-test'))`);
    const mark = marks ? 'passrat-test' : '';
    let got = await fill(site, pw, mark);
    if (process.env.RETRY && got !== want) { console.log('first try', got); got = await fill(site, pw, mark); }
    let ok = got === want, extra = '';
    if (check) { const v = await pane.webContents.executeJavaScript('({v:document.getElementById("p").value,ev})'); ok = ok && v.v === pw; extra = JSON.stringify(v.ev); }
    if (!ok) bad++; console.log(ok ? 'PASS' : 'FAIL', name, '->', got, Date.now() - t0 + 'ms', extra);
  };
  await t('fills the matching site', site + '/login.html', 'filled', true);
  await t('fills again after a reload', site + '/login.html', 'filled', true);
  await t('ignores hidden decoy boxes', site + '/hidden.html', 'filled', true);
  await t('refuses a different site', other + '/login.html', 'noPage');
  await t('refuses the login framed in another site', other + '/framed.html', 'embedded');
  await t('refuses two password boxes', site + '/two.html', 'severalFields');
  await t('refuses a page without a password box', site + '/none.html', 'noField');
  const values = () => pane.webContents.executeJavaScript('[...document.querySelectorAll("input[type=password]")].map((el) => el.value)');
  const is = async (name, want) => { const got = await values(), ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) bad++; console.log(ok ? 'PASS' : 'FAIL', name, got.map((v) => v.length)); };
  await t('fills both marked boxes', site + '/change.html', 'filled', true, ['p', 'p2']); await is('leaves the old password alone', ['', pw, pw]);
  await t('refuses when no box is marked', site + '/change.html', 'noField', false, []); await is('filled nothing', ['', '', '']);
  await t('refuses three marked boxes', site + '/change.html', 'severalFields', false, ['p0', 'p', 'p2']);
  await t('refuses a marked box on another site', other + '/change.html', 'noPage', false, ['p']); await is('filled nothing there', ['', '', '']);
  console.log('DONE', bad); process.exit(bad ? 1 : 0);
});
