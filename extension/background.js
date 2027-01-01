// Passes requests to the PassRat app. No password ever comes back: the app puts it in the page itself. A sign-in code does, for the popup or for a site the person linked it to.
const HOST = 'com.thexssrat.passrat';

function ask(request) {
  return new Promise((resolve) => {
    // A port, unlike a single message, keeps this worker alive while you approve.
    const port = chrome.runtime.connectNative(HOST);
    port.onMessage.addListener((reply) => { resolve(reply); port.disconnect(); });
    port.onDisconnect.addListener(() => { void chrome.runtime.lastError; resolve({ ok: false, code: 'noHost' }); });
    port.postMessage(request);
  });
}

chrome.runtime.onMessage.addListener((message, sender, respond) => {
  if (sender.id !== chrome.runtime.id || !['match', 'fill', 'add', 'codes', 'code', 'linkCode', 'siteCode', 'passkeyCreate', 'passkeyGet', 'assign', 'create', 'register'].includes(message.action)) return;
  const popup = sender.url === chrome.runtime.getURL('popup.html');
  // For a page, Chrome says which site it is. The page can't choose that itself.
  if (!popup && (sender.frameId !== 0 || ['add', 'codes', 'code', 'linkCode'].includes(message.action))) return;
  if (popup && (message.passkey || ['siteCode', 'assign', 'create', 'register'].includes(message.action))) return;
  const site = popup ? message.site : sender.origin;
  ask({ action: message.action, site, id: message.id, passkey: message.passkey, username: message.username, fields: message.fields, mark: message.mark, length: message.length }).then(respond);
  return true;
});

// Chrome's own right-click menu. A page can't open it, click in it or see it.
const MENU = { assign: 'Generate password and assign to…', create: 'Generate password and make a new username…', register: 'Fill in registration information…' };
function menu() {
  chrome.contextMenus.removeAll(() => {
    for (const [id, title] of Object.entries(MENU)) {
      chrome.contextMenus.create({ id, title, contexts: ['editable'], documentUrlPatterns: ['https://*/*', 'http://localhost/*', 'http://127.0.0.1/*'] });
    }
  });
}
chrome.runtime.onInstalled.addListener(menu);
chrome.runtime.onStartup.addListener(menu);
chrome.contextMenus.onClicked.addListener((info, tab) => {
  if (!tab || !MENU[info.menuItemId]) return;
  // The page asks from there, so Chrome still says which site it is. A page from before an update of the extension doesn't answer.
  chrome.tabs.sendMessage(tab.id, { menu: info.menuItemId, framed: !!info.frameId }, { frameId: 0 }).catch(() => {});
});
