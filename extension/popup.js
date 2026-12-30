const $ = (id) => document.getElementById(id);

/** The accounts from an authenticator app. The page never hears about them: it only gets the one code the person fills in. */
async function signInCodes(tab, url) {
  const reply = await chrome.runtime.sendMessage({ action: 'codes' });
  if (!reply?.codes?.length) return;
  const say = (text) => { $('said').textContent = text; $('said').hidden = !text; };
  // Only for the order. A name can't prove that this is the right site, so the person picks, and the button names the site.
  const host = url ? url.hostname.split('.') : [];
  const fits = ({ title }) => title.toLowerCase().split(/[^\p{L}\p{N}]+/u).some((word) => word.length > 2 && host.includes(word));
  const codes = [...reply.codes].sort((a, b) => fits(b) - fits(a));
  let timer = 0;

  async function show(code) {
    clearInterval(timer);
    $('shown').hidden = true;
    say('');
    // Often it was approved earlier today, and nothing asks.
    const slow = setTimeout(() => say('Approve with Touch ID. If this window closes, open it again and pick the account once more.'), 500);
    const { ok, code: why, digits } = await chrome.runtime.sendMessage({ action: 'code', id: code.id }) ?? {};
    clearTimeout(slow);
    if (!ok) {
      say({ notFound: 'That account is no longer in PassRat.', busy: 'Something else is waiting for your approval.', notApproved: 'Not shown, because it wasn\'t approved.' }[why] || 'PassRat didn\'t answer. Open the PassRat app, then try again.');
      return;
    }
    say('');
    const start = Date.now();
    let now = '';
    const tick = () => {
      const gone = Math.floor((Date.now() - start) / 1000), first = gone < digits.seconds;
      // The next one also ends, but this window doesn't ask for more by itself.
      if (gone >= 30) { clearInterval(timer); $('shown').hidden = true; say('Pick the account again for a new code.'); return; }
      now = first ? digits.now : digits.next;
      $('digits').textContent = now.length === 6 ? `${now.slice(0, 3)} ${now.slice(3)}` : now;
      $('count').textContent = first ? `Changes in ${digits.seconds - gone} second${digits.seconds - gone === 1 ? '' : 's'}` : 'New code';
    };
    $('whose').textContent = [code.title, code.account].filter(Boolean).join(', ');
    $('copy').textContent = 'Copy';
    $('copy').onclick = async () => { await navigator.clipboard.writeText(now); $('copy').textContent = 'Copied'; };
    $('put').hidden = !url;
    $('put').textContent = `Fill in on ${url?.host}`;
    $('put').onclick = async () => {
      // The tab can be on another site by now. The page checks this against its own address.
      const done = await chrome.tabs.sendMessage(tab.id, { code: now, site: url.origin }, { frameId: 0 }).catch(() => null);
      if (done) window.close(); else say(done === false ? 'There is no box for a code on this page. Click in the box first, or copy the code.' : 'This page can\'t be filled in. Reload it, or copy the code.');
    };
    tick();
    timer = setInterval(tick, 250);
    $('shown').hidden = false;
  }

  const list = () => {
    const words = $('find').value.trim().toLowerCase();
    $('codes').replaceChildren(...codes.filter((code) => `${code.title} ${code.account}`.toLowerCase().includes(words)).map((code) => {
      const row = document.createElement('button'), more = document.createElement('small');
      more.textContent = code.account;
      row.append(code.title, more);
      row.onclick = () => show(code);
      return row;
    }));
  };
  $('find').hidden = codes.length < 6;
  $('find').oninput = list;
  $('signin').hidden = false;
  list();
}

(async () => {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  let url; try { url = new URL(tab.url); } catch { /* no address */ }
  if (!url || !/^https?:$/.test(url.protocol)) { $('note').textContent = 'Open a login page first.'; signInCodes(tab, null); return; }
  signInCodes(tab, url);
  const site = url.origin;
  $('site').textContent = site;
  const reply = await chrome.runtime.sendMessage({ action: 'match', site });
  if (!reply?.ok) {
    $('note').textContent = {
      badSite: 'PassRat only works on https pages.',
      noApp: 'Open the PassRat app, then try again.',
    }[reply?.code] || 'Chrome can\'t reach PassRat. Open the PassRat app once, then restart Chrome.';
    return;
  }
  $('note').textContent = reply.logins.length ? 'Pick a login to fill:' : 'No login saved for this site.';
  for (const login of reply.logins) {
    const row = document.createElement('button');
    row.textContent = (login.username || 'No username') + (login.version ? ` (${login.version})` : '');
    row.onclick = async () => {
      try { await chrome.tabs.sendMessage(tab.id, { login }, { frameId: 0 }); window.close(); } catch (error) {
        if (/Receiving end/.test(error.message)) $('note').textContent = 'Reload the page, then try again.'; else window.close();
      }
    };
    $('logins').append(row);
  }
  $('add').hidden = false;
  $('add').onclick = async () => {
    const added = await chrome.runtime.sendMessage({ action: 'add', site });
    if (added?.ok) window.close(); else $('note').textContent = 'An entry box is already open in PassRat.';
  };
})();
