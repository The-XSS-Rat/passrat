const $ = (id) => document.getElementById(id);
(async () => {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  let url; try { url = new URL(tab.url); } catch { /* no address */ }
  if (!url || !/^https?:$/.test(url.protocol)) { $('note').textContent = 'Open a login page first.'; return; }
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
