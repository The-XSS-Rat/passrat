// The sign-up inbox. Cloudflare's Email Routing hands each mail to takeMail, which encrypts it for the Mac's public key and stores it.
// Nothing readable goes to the bucket and nothing goes to a log. The Mac alone has the key that opens mail-<id>.bin.
// Each device on the Mac's list gets a copy of its own, mail-<id>-<device>.bin, that only that device's key opens.
import PostalMime from "postal-mime";

const FOLDER = "passrat/", LARGEST = 5 * 1024 * 1024, WAITING = 500, DEVICES = 50, PAGE = 1024 * 1024, PLAIN = 256 * 1024, CURVE = { name: "ECDH", namedCurve: "P-256" };
export const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const MAIL = /^mail-[0-9a-f]{32}\.bin$/; // the Mac's copy of a mail, one for each mail
const LOCAL = /^registers(\+[a-z0-9._-]{1,40})?$/;
const CONTROLS = /[\u0000-\u0008\u000B-\u001F\u007F-\u009F]/g; // all but newline and tab
const ENTITIES = { amp: "&", lt: "<", gt: ">", quot: '"', nbsp: " " };

const bytes = (text) => new TextEncoder().encode(text);
function joined(...parts) {
  const all = new Uint8Array(parts.reduce((length, part) => length + part.length, 0));
  let at = 0;
  for (const part of parts) { all.set(part, at); at += part.length; }
  return all;
}
// Without control characters, and cut off, never refused. Half a character left at the end is replaced, because the Mac can't read it.
const cut = (value, limit) => String(value ?? "").replace(/\r\n?/g, "\n").replace(CONTROLS, "").slice(0, limit).toWellFormed();

/** The box: the ephemeral public key (65), the iv (12), then AES-256-GCM's ciphertext and tag. Only the private key of `publicKey` opens it. */
export async function seal(plain, id, publicKey, ephemeral) {
  ephemeral ??= await crypto.subtle.generateKey(CURVE, false, ["deriveBits"]);
  const reader = await crypto.subtle.importKey("raw", publicKey, CURVE, false, []);
  const shared = await crypto.subtle.deriveBits({ name: "ECDH", public: reader }, ephemeral.privateKey, 256);
  const sender = new Uint8Array(await crypto.subtle.exportKey("raw", ephemeral.publicKey)), iv = crypto.getRandomValues(new Uint8Array(12));
  const material = await crypto.subtle.importKey("raw", shared, "HKDF", false, ["deriveBits"]);
  const secret = await crypto.subtle.deriveBits({ name: "HKDF", hash: "SHA-256", salt: new Uint8Array(), info: joined(bytes("passrat-mail-v1"), sender, publicKey) }, material, 256);
  const aes = await crypto.subtle.importKey("raw", secret, "AES-GCM", false, ["encrypt"]);
  const sealed = await crypto.subtle.encrypt({ name: "AES-GCM", iv, additionalData: bytes("passrat-mail-v1 " + id) }, aes, plain);
  return joined(sender, iv, new Uint8Array(sealed));
}

/** A public key from its base64. Throws at what isn't a 65-byte point on the curve. */
async function publicKey(text) {
  const key = Uint8Array.from(atob(text), (c) => c.charCodeAt(0));
  await crypto.subtle.importKey("raw", key, CURVE, false, []); // refuses what isn't a point on the curve
  if (key.length !== 65) throw new Error();
  return key;
}

/** The Mac's public key and the devices that read along, or nothing while the inbox is off.
 * A bad entry is skipped, so it never costs anyone a mail. The first 50 good ones count. */
async function readers(env) {
  try {
    const file = await (await env.VAULT.get(FOLDER + "mail-key.json")).json(), mac = await publicKey(file.key), devices = new Map();
    for (const entry of Array.isArray(file.devices) ? file.devices : []) {
      if (devices.size === DEVICES) break;
      const id = entry?.id;
      if (typeof id !== "string" || !UUID.test(id) || devices.has(id)) continue;
      try { devices.set(id, await publicKey(entry.key)); } catch { continue; }
    }
    return { mac, devices };
  } catch { return null; }
}

async function full(env) {
  let cursor, waiting = 0;
  do {
    const found = await env.VAULT.list({ prefix: FOLDER + "mail-", cursor });
    waiting += found.objects.filter((file) => MAIL.test(file.key.slice(FOLDER.length))).length; // the devices' copies don't count
    cursor = found.truncated ? found.cursor : undefined;
  } while (cursor);
  return waiting >= WAITING;
}

/** registers@ or registers+anything@, at one of our domains. */
function ours(address, env) {
  const [local, domain, more] = String(address ?? "").toLowerCase().split("@");
  return more === undefined && LOCAL.test(local) && !!domain && (env.MAIL_DOMAINS ?? "").toLowerCase().split(",").map((name) => name.trim()).includes(domain);
}

const decode = (text) => text.replace(/&(?:#x([0-9a-f]+)|#([0-9]+)|(amp|lt|gt|quot|nbsp));/gi, (_, hex, decimal, name) => {
  if (name) return ENTITIES[name.toLowerCase()];
  const code = hex ? parseInt(hex, 16) : Number(decimal);
  return code <= 0x10ffff ? String.fromCodePoint(code) : "\uFFFD";
});

/** Where the tag that starts at `from` ends, or -1. A ">" inside a quoted value doesn't end it. */
function tagEnd(html, from) {
  let quote = "", last = "";
  for (let i = from; i < html.length; i++) {
    const c = html[i];
    if (quote) { if (c === quote) quote = ""; continue; }
    if (c === ">") return i;
    if ((c === '"' || c === "'") && last === "=") quote = c;
    if (c.trim()) last = c;
  }
  return -1;
}

/** The address of a link, when it is a web address. As a browser reads it, so what is kept can't be read another way elsewhere. */
function webAddress(tag) {
  for (const [, name, double, single, bare] of tag.matchAll(/([^\s"'=<>\/]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+)))?/g)) {
    if (name.toLowerCase() !== "href") continue;
    const address = decode(double ?? single ?? bare ?? "").trim();
    try { const url = new URL(address); return ["http:", "https:"].includes(url.protocol) ? cut(url.href, 2000) : null; } catch { return null; }
  }
  return null;
}

/** HTML as plain text, with each link's address after its words. It reads once from start to end, so no mail can make it slow. */
function fromHTML(html) {
  const out = [], links = [], tags = /<(\/?)([a-z][a-z0-9:-]*)|<!--|<[!?\/]/iy;
  let at = 0, link = null, head = false;
  const words = (to) => { if (!head) out.push(decode(html.slice(at, to).replace(/\s+/g, " "))); };
  const close = () => { if (link) out.push(` (${link})`); link = null; };
  for (let open = html.indexOf("<"); open >= 0; open = html.indexOf("<", Math.max(at, open + 1))) {
    tags.lastIndex = open;
    const found = tags.exec(html);
    if (!found) continue; // a "<" that is just text
    words(open);
    if (found[0] === "<!--") {
      const end = html.indexOf("-->", open + 4);
      at = end < 0 ? html.length : end + 3;
      continue;
    }
    const end = tagEnd(html, open + found[0].length);
    at = end < 0 ? html.length : end + 1; // a tag that never ends takes the rest with it, as in a browser
    const closing = found[1] === "/", name = found[2]?.toLowerCase();
    if (!name || end < 0) continue;
    // The head ends where its own tags stop, so one that is never closed doesn't swallow the mail.
    if (head && !/^(title|meta|link|base|style|script|noscript|template|head|html)$/.test(name)) head = false;
    if (name === "head") head = !closing;
    else if ((name === "script" || name === "style") && !closing) {
      const after = new RegExp(`</${name}(?=[\\s/>])`, "gi");
      after.lastIndex = at;
      at = after.exec(html)?.index ?? html.length;
    } else if (name === "a") {
      close();
      if (!closing && (link = webAddress(html.slice(open + 2, end)))) links.push(link);
    } else if (name === "br" || (closing && /^(p|div|tr|li|h[1-6])$/.test(name))) out.push("\n");
    else if (closing && (name === "td" || name === "th")) out.push(" "); // so two cells don't run into one word
  }
  words(html.length);
  close();
  const text = out.join("").replace(/ {2,}/g, " ").split("\n").map((line) => line.trim()).join("\n").replace(/\n{3,}/g, "\n\n").trim();
  return { text, links };
}

/** What the Mac and the devices get to see of a mail. Attachments are dropped, only their names stay.
 * The text of an HTML mail is always made here, because the parser's own text of it shows links of every kind.
 * Only the first megabyte of HTML is read, so no mail can use up the Worker's memory. */
async function contents(message, env) {
  const mail = await PostalMime.parse(message.raw), page = fromHTML((mail.html ?? "").slice(0, PAGE));
  const to = (mail.to ?? []).flatMap((entry) => entry.group ?? [entry]).find((entry) => ours(entry.address, env))?.address ?? message.to;
  return {
    at: Math.floor(Date.now() / 1000), from: cut(mail.from?.address || message.from, 320), to: cut(to, 320), subject: cut(mail.subject, 500),
    text: cut(page.text || (mail.html ? "" : (mail.text ?? "").trim()), 100000), links: page.links.slice(0, 50),
    attachments: mail.attachments.filter((file) => file.filename).slice(0, 20).map((file) => cut(file.filename, 200)),
  };
}

/** The mail as JSON, at most 256 KB, because every device keeps a copy. The end of the text goes first: all else is far smaller than that.
 * It goes character by character, at most the 100,000 the text can have, so it takes no longer for a bigger mail. */
function packed(mail) {
  const plain = bytes(JSON.stringify(mail));
  let over = plain.length - PLAIN;
  if (over <= 0) return plain;
  const characters = [...mail.text]; // whole characters, never half of one
  while (over > 0 && characters.length) over -= bytes(JSON.stringify(characters.pop())).length - 2; // without its quotes
  return bytes(JSON.stringify({ ...mail, text: characters.join("") }));
}

export async function takeMail(message, env) {
  if (!ours(message.to, env)) return message.setReject("No such address");
  if (message.rawSize > LARGEST) return message.setReject("Too large");
  const keys = await readers(env);
  if (!keys) return message.setReject("This inbox is off");
  if (await full(env)) return message.setReject("This inbox is full");
  const id = [...crypto.getRandomValues(new Uint8Array(16))].map((b) => b.toString(16).padStart(2, "0")).join("");
  const plain = packed(await contents(message, env));
  await env.VAULT.put(`${FOLDER}mail-${id}.bin`, await seal(plain, id, keys.mac));
  // The Mac's copy is in by now, so a copy that fails costs only that device this mail.
  for (const [device, key] of keys.devices) {
    try { await env.VAULT.put(`${FOLDER}mail-${id}-${device}.bin`, await seal(plain, id, key)); } catch {}
  }
}
