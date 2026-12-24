// The page that shows PassRat's alerts, for the Home Screen of an iPhone or an Android phone.
// The QR code on the Mac opens it with a secret and the Mac's sender key after the #, which a browser never sends.
// The page encrypts its push address with that secret. The Mac sends the alerts itself, so this Worker can't read or send any.
import ICON from "./icon.js";

// A page on an iPhone's Home Screen has its own storage and doesn't get the #, so there the person pastes the code.
const script = `
const $ = (id) => document.getElementById(id), show = (id) => { for (const part of document.querySelectorAll("section")) part.hidden = part.id !== id; };
const say = (text) => { $("problem").textContent = text; };
const web = (data) => btoa(String.fromCharCode(...data)).replace(/\\+/g, "-").replace(/\\//g, "_").replace(/=/g, "");
const raw = (text) => Uint8Array.from(atob(text.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
const base = (data) => btoa(String.fromCharCode(...data)), bytes = (text) => new TextEncoder().encode(text);
const read = (text) => { const code = (text ?? "").trim().split("#").pop(); return /^[A-Za-z0-9_-]{130}$/.test(code) ? code : null; };
const home = matchMedia("(display-mode: standalone)").matches || navigator.standalone === true;
const apple = /iPhone|iPad/.test(navigator.userAgent) || (navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1);
let code = read(location.hash);
history.replaceState(null, "", location.pathname);

if ("serviceWorker" in navigator) navigator.serviceWorker.register("/phone/worker.js", { scope: "/phone" });
const saved = JSON.parse(localStorage.getItem("phone") ?? "null");

if (apple && !home) { show("add"); if (!code) { $("copy").hidden = true; say("Scan the QR code on your Mac with this phone's camera first."); } }
else if (!("PushManager" in window)) { show("none"); }
else if (code) show("allow");
else if (saved) { $("number").textContent = saved.number; show("done"); }
else show("paste");

$("copy").onclick = async () => { try { await navigator.clipboard.writeText(code); $("copy").textContent = "Copied"; } catch { say("Copying didn't work. Scan the code again."); } };
$("read").onclick = async () => { let text = ""; try { text = await navigator.clipboard.readText(); } catch {} use(text); };
$("typed").oninput = () => { if (read($("typed").value)) use($("typed").value); };
function use(text) { code = read(text); if (!code) return say("That isn't the code. Scan the QR code on your Mac again, then tap Copy Code."); say(""); show("allow"); }
$("again").onclick = () => { say(""); show("paste"); };

$("turnon").onclick = async () => {
  say(""); $("turnon").disabled = true;
  try {
    if (await Notification.requestPermission() !== "granted") return say("Notifications are off for PassRat. Turn them on in your phone's settings, then try again.");
    const all = raw(code), sender = all.slice(32), from = await crypto.subtle.importKey("raw", all.slice(0, 32), "HKDF", false, ["deriveBits"]);
    const derive = async (info) => new Uint8Array(await crypto.subtle.deriveBits({ name: "HKDF", hash: "SHA-256", salt: new Uint8Array(), info: bytes(info) }, from, 256));
    const id = Array.from((await derive("passrat-phone-id-v1")).slice(0, 16), (b) => b.toString(16).padStart(2, "0")).join("");
    const worker = await navigator.serviceWorker.ready;
    // One from another Mac has another sender key, and then subscribing fails.
    const old = await worker.pushManager.getSubscription(), same = old && web(new Uint8Array(old.options.applicationServerKey ?? [])) === web(sender);
    if (old && !same) await old.unsubscribe();
    const push = same ? old : await worker.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: sender });
    const key = crypto.getRandomValues(new Uint8Array(32)), iv = crypto.getRandomValues(new Uint8Array(12));
    const answer = { endpoint: push.endpoint, publicKey: base(new Uint8Array(push.getKey("p256dh"))), auth: base(new Uint8Array(push.getKey("auth"))), key: base(key) };
    const aes = await crypto.subtle.importKey("raw", await derive("passrat-phone-pair-v1"), "AES-GCM", false, ["encrypt"]);
    const sealed = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv, additionalData: bytes("passrat-phone-v1 " + id) }, aes, bytes(JSON.stringify(answer))));
    const box = new Uint8Array(12 + sealed.length); box.set(iv); box.set(sealed, 12);
    const sent = await fetch("/v1/phone/" + id, { method: "PUT", body: box });
    if (sent.status === 404) return say("This code was used already or is too old. Make a new QR code on your Mac.");
    if (!sent.ok) return say("That didn't work. Try again in a minute.");
    const start = bytes("passrat-phone-number-v1"), whole = new Uint8Array(start.length + box.length); whole.set(start); whole.set(box, start.length);
    const digits = String(new DataView(await crypto.subtle.digest("SHA-256", whole)).getUint32(0) % 1000000).padStart(6, "0"), number = digits.slice(0, 3) + " " + digits.slice(3);
    // For what the Mac and this page may tell each other later. It can be used here, but not read out.
    await keep(await crypto.subtle.importKey("raw", key, "HKDF", false, ["deriveKey", "deriveBits"]));
    localStorage.setItem("phone", JSON.stringify({ id, number }));
    $("number").textContent = number; show("done");
  } catch { say("Alerts could not be turned on. Try again."); } finally { $("turnon").disabled = false; }
};
const keep = (key) => new Promise((done, fail) => {
  const open = indexedDB.open("passrat", 1);
  open.onupgradeneeded = () => open.result.createObjectStore("keys");
  open.onerror = () => fail(open.error);
  open.onsuccess = () => { const change = open.result.transaction("keys", "readwrite"); change.objectStore("keys").put(key, "mac"); change.oncomplete = () => { open.result.close(); done(); }; change.onerror = () => fail(change.error); };
});`;

// Safari ends the subscription of a page that gets a push and shows nothing, so there is always an alert.
const worker = `
const words = { question: "Claude has a question for you.", access: "An agent asks for access.", device: "A device is waiting to join.", attention: "Claude needs you.", hello: "Alerts from your Mac work." };
self.addEventListener("install", () => self.skipWaiting());
self.addEventListener("activate", (event) => event.waitUntil(self.clients.claim()));
self.addEventListener("push", (event) => {
  let kind; try { kind = event.data.json().kind; } catch {}
  const known = Object.hasOwn(words, kind) ? kind : "attention";
  event.waitUntil(self.registration.showNotification("PassRat", { body: words[known] + (known === "hello" ? "" : " Open PassRat on your Mac."), icon: "/phone/icon.png", tag: known, renotify: true }));
});
self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  event.waitUntil(self.clients.matchAll({ type: "window" }).then((open) => open[0] ? open[0].focus() : self.clients.openWindow("/phone")));
});`;

const manifest = { name: "PassRat Alerts", short_name: "PassRat Alerts", id: "/phone", start_url: "/phone", scope: "/phone", display: "standalone", background_color: "#ffffff", theme_color: "#ffffff",
  icons: [{ src: "/phone/icon.png", sizes: "192x192", type: "image/png" }] };
const style = `:root{color-scheme:light dark}body{font:17px/1.5 system-ui;max-width:30rem;margin:0 auto;padding:max(2.5rem,env(safe-area-inset-top)) 1.2rem 2rem}h1{font-size:1.7rem}
button{font:inherit;width:100%;padding:.8rem 1.1rem;margin:.4rem 0;border-radius:.7rem;border:1px solid;background:none;color:inherit}input{font:inherit;width:100%;box-sizing:border-box;padding:.7rem;border-radius:.7rem;border:1px solid}
#number{font-size:2.4rem;font-weight:700;font-variant-numeric:tabular-nums;margin:.5rem 0}#problem{color:light-dark(#b00020,#ff8a80)}[hidden]{display:none!important}`;

function page(headers) {
  const nonce = crypto.randomUUID();
  const html = `<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover"><title>PassRat Alerts</title>
<link rel="manifest" href="/phone/manifest.json"><link rel="apple-touch-icon" href="/phone/icon.png"><style nonce="${nonce}">${style}</style><h1>PassRat Alerts</h1>
<section id="add" hidden><p>1. Tap <b>Copy Code</b>.</p><button id="copy">Copy Code</button><p>2. Tap <b>Share</b>, then <b>Add to Home Screen</b>.</p><p>3. Open <b>PassRat Alerts</b> from your Home Screen and tap <b>Paste Code</b>.</p></section>
<section id="paste" hidden><p>On your Mac, open PassRat and make a QR code for phone alerts. Scan it with this phone's camera and copy the code.</p><button id="read">Paste Code</button><input id="typed" aria-label="Code" placeholder="Or paste it here" autocomplete="off" autocapitalize="off" spellcheck="false"></section>
<section id="allow" hidden><p>Your phone gets an alert when PassRat needs you on your Mac. Alerts never show names or passwords.</p><button id="turnon">Turn On Alerts</button></section>
<section id="done" hidden><p>Choose <b>Allow</b> on your Mac only if it shows this number:</p><p id="number"></p><p>You then get a first alert here. If you did that already, there is nothing to do.</p><button id="again">Use a New Code</button></section>
<section id="none" hidden><p>This browser can't show alerts. Use Safari on an iPhone, or Chrome on Android.</p></section>
<p id="problem" role="alert"></p><script nonce="${nonce}">${script}</script></html>`;
  return new Response(html, { headers: { ...headers, "Content-Type": "text/html; charset=utf-8",
    "Content-Security-Policy": `default-src 'none'; script-src 'nonce-${nonce}'; worker-src 'self'; style-src 'nonce-${nonce}'; connect-src 'self'; img-src 'self'; manifest-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'` } });
}

/** The page and what belongs to it, or nothing for another address. */
export function phonePage(route, headers) {
  const send = (body, type) => new Response(body, { headers: { ...headers, "Content-Type": type } });
  if (route === "GET /phone") return page(headers);
  if (route === "GET /phone/worker.js") return new Response(worker, { headers: { ...headers, "Content-Type": "text/javascript; charset=utf-8", "Service-Worker-Allowed": "/phone" } });
  if (route === "GET /phone/manifest.json") return send(JSON.stringify(manifest), "application/manifest+json");
  if (route === "GET /phone/icon.png") return send(Uint8Array.from(atob(ICON), (c) => c.charCodeAt(0)), "image/png");
}
