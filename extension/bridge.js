// Carries passkey questions from the page to PassRat. Chrome itself tells the app which site asks, so a page can't pretend to be another.
globalThis.passrat = { offer: null };
if (window.top === window) {
  const answer = (n, reply) => dispatchEvent(new CustomEvent(`passrat-answer-${n}`, { detail: JSON.stringify(reply) }));
  const allowed = (action) => document.featurePolicy?.allowsFeature(action === 'passkeyCreate' ? 'publickey-credentials-create' : 'publickey-credentials-get') ?? true;
  addEventListener('passrat-ask', (event) => {
    let question;
    try { question = JSON.parse(event.detail); } catch { return; }
    const { n, action, quiet, passkey } = question;
    if (!chrome.runtime?.id || !['passkeyCreate', 'passkeyGet'].includes(action) || !allowed(action)) return;
    dispatchEvent(new CustomEvent(`passrat-heard-${n}`));
    if (quiet) {
      // Nothing pops up by itself. The key in the login box shows these.
      globalThis.passrat.offer = { n, passkey, pick: (id) => chrome.runtime.sendMessage({ action, passkey, id }).then((reply) => { if (reply.ok) { answer(n, reply); globalThis.passrat.offer = null; } return reply; }) };
      globalThis.passrat.look?.();
      return;
    }
    chrome.runtime.sendMessage({ action, passkey }).then((reply) => answer(n, reply), () => answer(n, { ok: false, code: 'none' }));
  });
  addEventListener('passrat-drop', (event) => { if (globalThis.passrat.offer?.n === event.detail) { globalThis.passrat.offer = null; globalThis.passrat.look?.(); } });
}
