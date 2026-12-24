// Passes requests to the PassRat app. No password ever comes back: the app puts it in the page itself.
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
  if (sender.id !== chrome.runtime.id || !['match', 'fill', 'add', 'passkeyCreate', 'passkeyGet'].includes(message.action)) return;
  const popup = sender.url === chrome.runtime.getURL('popup.html');
  // For a page, Chrome says which site it is. The page can't choose that itself.
  if (!popup && (sender.frameId !== 0 || message.action === 'add')) return;
  if (popup && message.passkey) return;
  const site = popup ? message.site : sender.origin;
  ask({ action: message.action, site, id: message.id, passkey: message.passkey }).then(respond);
  return true;
});
