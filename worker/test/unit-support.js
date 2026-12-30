// Made-up stand-ins for what the Worker gets from Cloudflare: a bucket, Durable Objects and a rate limiter.
import { createHash, randomBytes, randomUUID, webcrypto } from "node:crypto";
import { registerHooks } from "node:module";

// Node has no "cloudflare:workers", so it gets a stub with the one class the Worker uses.
const stub = "export class DurableObject { constructor(ctx, env) { this.ctx = ctx; this.env = env; } }";
registerHooks({ resolve: (specifier, context, next) => (specifier === "cloudflare:workers" ? { url: "data:text/javascript," + encodeURIComponent(stub), shortCircuit: true } : next(specifier, context)) });
// A made-up stand-in for the streams that Cloudflare has: it checks the length it was promised.
globalThis.FixedLengthStream ??= class {
  constructor(length) {
    let sent = 0;
    const pipe = new TransformStream({
      transform(chunk, out) { sent += chunk.byteLength; if (sent > length) out.error(new Error("too long")); else out.enqueue(chunk); },
      flush(out) { if (sent !== length) out.error(new Error("wrong length")); },
    });
    this.readable = pipe.readable; this.writable = pipe.writable;
  }
};

export const { default: worker, Once } = await import("../src/index.js");

export const site = "https://passrat.example.workers.dev", ip = "192.0.2.1";
export const sha = (data) => createHash("sha256").update(data).digest("hex");
export const hexId = (bytes = 16) => randomBytes(bytes).toString("hex");
export const soon = () => Math.floor(Date.now() / 1000) + 600;
export const DAY = 86400;

const bytesOf = (value) => (typeof value === "string" ? new TextEncoder().encode(value) : Uint8Array.from(value instanceof ArrayBuffer ? new Uint8Array(value) : value));
const text = (data) => new TextDecoder().decode(data);

/** An in-memory bucket with the calls the Worker makes. Listing pages at `pageSize` files, like the real one. */
export function bucket({ pageSize = 1000 } = {}) {
  const files = new Map();
  const entry = (key, { data, uploaded }) => ({
    key, size: data.byteLength, uploaded, httpEtag: `"${createHash("md5").update(data).digest("hex")}"`,
    body: new Response(data).body, json: async () => JSON.parse(text(data)), text: async () => text(data), arrayBuffer: async () => data.slice().buffer,
  });
  return {
    files,
    async put(key, value) { files.set(key, { data: bytesOf(value), uploaded: new Date() }); return entry(key, files.get(key)); },
    async get(key) { return files.has(key) ? entry(key, files.get(key)) : null; },
    async head(key) { return files.has(key) ? entry(key, files.get(key)) : null; },
    async delete(keys) { for (const key of [keys].flat()) files.delete(key); },
    async list({ prefix = "", cursor, limit = 1000 } = {}) {
      const keys = [...files.keys()].filter((key) => key.startsWith(prefix)).sort();
      const start = cursor ? Number(cursor) : 0, end = start + Math.min(limit, pageSize);
      const objects = keys.slice(start, end).map((key) => entry(key, files.get(key)));
      const truncated = end < keys.length;
      return { objects: objects.map(({ key, size, uploaded, httpEtag }) => ({ key, size, uploaded, httpEtag })), truncated, cursor: truncated ? String(end) : undefined };
    },
    /** Makes a file look as old as the given seconds. */
    age(key, seconds) { files.get(key).uploaded = new Date(Date.now() - seconds * 1000); },
  };
}

/** The Durable Objects, with their storage in memory. The real object takes one request at a time, so these wait in line. */
export function durables() {
  const made = new Map();
  const queued = (object) => {
    let line = Promise.resolve();
    return new Proxy(object, { get(target, key) {
      const value = Reflect.get(target, key);
      if (typeof value !== "function") return value;
      return (...args) => { const run = line.then(() => value.apply(target, args)); line = run.catch(() => {}); return run; };
    } });
  };
  const storage = () => { const values = new Map(); return { get: async (key) => values.get(key), put: async (key, value) => { values.set(key, value); }, delete: async (key) => values.delete(key) }; };
  return { idFromName: (name) => name, get: (name) => { if (!made.has(name)) made.set(name, queued(new Once({ storage: storage() }))); return made.get(name); } };
}

/** A made-up environment. Pass VAULT or LIMIT to change them. */
export function makeEnv(extra = {}) {
  return { VAULT: bucket(), ONCE: durables(), ...extra };
}

/** Collects what the Worker hands to waitUntil, so a test can wait for it. */
export function context() {
  const pending = [];
  return { waitUntil: (promise) => pending.push(promise), done: () => Promise.all(pending) };
}

export const allow = { limit: async () => ({ success: true }) };
export const deny = { limit: async () => ({ success: false }) };

export async function put(env, name, value) { return env.VAULT.put("passrat/" + name, typeof value === "string" || Buffer.isBuffer(value) || value instanceof Uint8Array ? value : JSON.stringify(value)); }
export const has = async (env, name) => !!(await env.VAULT.head("passrat/" + name));
export const read = async (env, name) => Buffer.from(await (await env.VAULT.get("passrat/" + name)).arrayBuffer());
export const readJSON = async (env, name) => JSON.parse((await read(env, name)).toString());

/** Sends one request to the Worker. Pass ctx to collect waitUntil work. */
export function send(env, method, path, { body, headers = {}, token, address = ip, ctx = context() } = {}) {
  const init = { method, body, headers: { "CF-Connecting-IP": address, ...headers, ...(token ? { Authorization: "Bearer " + token } : {}) } };
  return worker.fetch(new Request(new URL(path, site), init), env, ctx);
}
export const redeemSerial = (env, access, device, opts) => send(env, "POST", "/v1/redeem", { ...opts, body: JSON.stringify({ access, device }) });

/** A made-up serial key, as the Mac writes it. */
export async function makeSerial(env, more = {}) {
  const access = randomBytes(32), id = sha(access), owner = randomUUID();
  await put(env, `serial-${id}.json`, { expires: soon(), owner, macs: [owner], proof: "cHJvb2Y=", ...more });
  return { access: access.toString("base64"), id, owner };
}

/** A made-up one-time link, sealed the way the Mac seals it. The key only goes in the fragment. */
export async function sealLink(env, { kind = "text", name = "", content = "", expires = soon(), id = hexId(16) } = {}) {
  const key = randomBytes(32), nonce = randomBytes(12), head = Buffer.from(JSON.stringify({ kind, name })), size = Buffer.alloc(4);
  size.writeUInt32BE(head.length);
  const aes = await webcrypto.subtle.importKey("raw", key, "AES-GCM", false, ["encrypt"]);
  const sealed = Buffer.from(await webcrypto.subtle.encrypt({ name: "AES-GCM", iv: nonce, additionalData: Buffer.from("passrat-link-v1 " + id) }, aes, Buffer.concat([size, head, Buffer.from(content)])));
  await put(env, `link-${id}.json`, { expires }); await put(env, `link-${id}.bin`, Buffer.concat([nonce, sealed]));
  return { id, key: key.toString("base64url") };
}

/** Opens a sealed link the way the page does, to check what the Worker handed out. */
export async function openLink(bytes, { id, key }) {
  const aes = await webcrypto.subtle.importKey("raw", Buffer.from(key, "base64url"), "AES-GCM", false, ["decrypt"]);
  const plain = Buffer.from(await webcrypto.subtle.decrypt({ name: "AES-GCM", iv: bytes.subarray(0, 12), additionalData: Buffer.from("passrat-link-v1 " + id) }, aes, bytes.subarray(12)));
  const size = plain.readUInt32BE(0), head = JSON.parse(plain.subarray(4, 4 + size).toString());
  return { ...head, content: plain.subarray(4 + size).toString() };
}

/** The headers that every answer of the Worker has. */
export const safe = { "cache-control": "no-store", "x-content-type-options": "nosniff", "referrer-policy": "no-referrer", "x-robots-tag": "noindex" };
export function assertSafe(assert, response) {
  for (const [name, value] of Object.entries(safe)) assert.equal(response.headers.get(name), value, name);
}
