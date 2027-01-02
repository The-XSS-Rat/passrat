// Passes on encrypted files from PassRat's private bucket. It has no key that opens any of them.
// The owner's Mac controls it by writing and deleting files in that bucket, so it needs no owner password:
//   serial-<id>.json  {expires, owner, macs, proof}   a serial key. Deleting it cancels the serial or cuts off its PC.
//   link-<id>.json    {expires}  and  link-<id>.bin   a one-time link. Deleting them cancels the link.
//   phone-<id>.json   {expires}  a QR code for phone alerts, see phone.js. The phone's encrypted answer becomes phone-<id>.bin.
//   ask-<id>.bin      the open questions for a phone, encrypted. While it's there, the phone may leave reply-<id>-<question>.bin.
// The Worker writes what happened, for the owner to see: used-<id>.json and opened-<id>.json.
//   mail-key.json     {key, devices}  the Mac's public key for the sign-up inbox. Deleting it turns the inbox off. Mail becomes mail-<id>.bin, see mail.js.
//                                    `devices` lists [{id, key}]: each gets its own mail-<id>-<device>.bin, which only that device may read.
import { DurableObject } from "cloudflare:workers";
import { takeMail, UUID } from "./mail.js";
import { page } from "./page.js";
import { phonePage } from "./phone.js";

const FOLDER = "passrat/", REPLIES = 20, CARD_LIMIT = 64 * 1024, CHANGES_LIMIT = 256 * 1024, PHONE_LIMIT = 8192, DAY = 86400;
const HEX = /^[0-9a-f]{64}$/;
const SAFE = { "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer", "X-Robots-Tag": "noindex" };

const now = () => Math.floor(Date.now() / 1000);
const json = (value, status = 200) => Response.json(value, { status, headers: SAFE });
const fail = (code, status) => json({ error: code }, status);
const hex = (buffer) => [...new Uint8Array(buffer)].map((b) => b.toString(16).padStart(2, "0")).join("");
const sha = async (data) => hex(await crypto.subtle.digest("SHA-256", typeof data === "string" ? new TextEncoder().encode(data) : data));
const readJSON = async (env, name) => { const file = await env.VAULT.get(FOLDER + name); try { return file && (await file.json()); } catch { return null; } };
const writeJSON = (env, name, value) => env.VAULT.put(FOLDER + name, JSON.stringify(value));

/** One for each serial, device or link. It runs one request at a time, which a plain file can't promise. */
export class Once extends DurableObject {
  /** The first caller wins. The same caller may ask again. */
  async claim(who) {
    const by = await this.ctx.storage.get("by");
    if (by !== undefined && by !== who) return false;
    await this.ctx.storage.put("by", who);
    return true;
  }
  async setToken(hash) { await this.ctx.storage.put("token", hash); }
  /** The device this token is for, and whether it's time to note that it was seen. */
  async check(hash) {
    if ((await this.ctx.storage.get("token")) !== hash) return null;
    const seen = (await this.ctx.storage.get("seen")) ?? 0, note = now() - seen > 3600;
    if (note) await this.ctx.storage.put("seen", now());
    return { device: await this.ctx.storage.get("by"), note };
  }
}
const once = (env, name) => env.ONCE.get(env.ONCE.idFromName(name));

async function redeem(request, env) {
  if (Number(request.headers.get("Content-Length") ?? 0) > 1000) return fail("too_large", 413);
  let access, device;
  try {
    const body = await request.json();
    access = Uint8Array.from(atob(body.access), (c) => c.charCodeAt(0));
    device = body.device;
  } catch { return fail("bad_serial", 403); }
  if (access.length !== 32 || typeof device !== "string" || !UUID.test(device)) return fail("bad_serial", 403);
  const id = await sha(access), serial = await readJSON(env, `serial-${id}.json`);
  if (!serial || (serial.macs ?? []).includes(device) || serial.owner === device) return fail("bad_serial", 403);
  // A used serial can be repeated by its own PC, also after the date, in case the answer got lost.
  const used = await readJSON(env, `used-${id}.json`);
  if (!used && !(serial.expires > now())) return fail("bad_serial", 403);
  // The device first: a device id that belongs to another serial must not use this one up.
  if (!(await once(env, `device ${device}`).claim(id)) || !(await once(env, `serial ${id}`).claim(device))) return fail("bad_serial", 403);
  const token = `${id}.${hex(crypto.getRandomValues(new Uint8Array(32)))}`;
  await once(env, `serial ${id}`).setToken(await sha(token));
  await writeJSON(env, `used-${id}.json`, { device, at: used?.at ?? now(), seen: now() });
  return json({ token, owner: serial.owner, proof: serial.proof });
}

/** Who is asking. The serial's file must still be there, so deleting it works at once. */
async function member(request, env) {
  const token = (request.headers.get("Authorization") ?? "").replace(/^Bearer /, ""), id = token.split(".")[0];
  if (token.length !== 129 || !HEX.test(id)) return null;
  const serial = await readJSON(env, `serial-${id}.json`);
  if (!serial) return null;
  const found = await once(env, `serial ${id}`).check(await sha(token));
  if (!found) return null;
  if (found.note) {
    const used = await readJSON(env, `used-${id}.json`);
    await writeJSON(env, `used-${id}.json`, { device: found.device, at: used?.at ?? now(), seen: now() });
  }
  return { device: found.device, owner: serial.owner };
}

// Saved files are never listed. Their random id is only in the encrypted list of who may open them, and so is their key.
const SAVED = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.passrat-file$/;
const mayRead = (who, name) => name === `${who.owner}.passrat-mac` || (name.endsWith(`_${who.device}.passrat-sync`) && UUID.test(name.slice(0, 36)) && name.length === 86)
  || (name.endsWith(`-${who.device}.bin`) && /^mail-[0-9a-f]{32}-/.test(name) && name.length === 78); // its own copy of a mail

async function* list(env, prefix) {
  let cursor;
  do {
    const found = await env.VAULT.list({ prefix: FOLDER + prefix, cursor });
    for (const file of found.objects) yield { name: file.key.slice(FOLDER.length), tag: file.httpEtag, at: file.uploaded.getTime() / 1000 };
    cursor = found.truncated ? found.cursor : undefined;
  } while (cursor);
}

async function files(request, env, name) {
  const who = await member(request, env);
  if (!who) return fail("cut_off", 401);
  if (name === undefined) {
    const mine = [];
    for await (const file of list(env, "")) if (mayRead(who, file.name)) mine.push({ name: file.name, tag: file.tag, at: Math.floor(file.at) }); // at: when it came, so a device can order its mails
    return json({ files: mine });
  }
  if (!mayRead(who, name) && !SAVED.test(name)) return fail("not_found", 404);
  const file = await env.VAULT.get(FOLDER + name);
  if (!file) return fail("not_found", 404);
  if (request.headers.get("If-None-Match") === file.httpEtag) { await file.body.cancel(); return new Response(null, { status: 304, headers: { ...SAFE, ETag: file.httpEtag } }); }
  return new Response(file.body, { headers: { ...SAFE, "Content-Type": "application/octet-stream", ETag: file.httpEtag } });
}

/** Stored under its own ending, so PassRat on the Mac never takes this PC for one of the owner's Macs. */
async function card(request, env) {
  const who = await member(request, env);
  if (!who) return fail("cut_off", 401);
  if (Number(request.headers.get("Content-Length") ?? 0) > CARD_LIMIT) return fail("too_large", 413);
  const data = await request.arrayBuffer();
  if (data.byteLength > CARD_LIMIT) return fail("too_large", 413);
  try { if (JSON.parse(new TextDecoder().decode(data)).id !== who.device) throw 0; } catch { return fail("bad_card", 400); }
  await env.VAULT.put(`${FOLDER}${who.device}.passrat-pc`, data);
  return json({});
}

/** What a device wants to change, encrypted for the owner's Macs. They decide whether this device may. */
async function changes(request, env) {
  const who = await member(request, env);
  if (!who) return fail("cut_off", 401);
  if (Number(request.headers.get("Content-Length") ?? 0) > CHANGES_LIMIT) return fail("too_large", 413);
  const data = await request.arrayBuffer();
  if (data.byteLength > CHANGES_LIMIT) return fail("too_large", 413);
  await env.VAULT.put(`${FOLDER}${who.device}.passrat-changes`, data);
  return json({});
}

/** Hands out a link's content once. Looking at the page doesn't count, only the button does. */
async function open(env, ctx, id) {
  const link = await readJSON(env, `link-${id}.json`);
  if (!link || !(link.expires > now())) return fail("gone", 404);
  const file = await env.VAULT.get(`${FOLDER}link-${id}.bin`);
  if (!file) return fail("gone", 404);
  if (!(await once(env, `link ${id}`).claim(crypto.randomUUID()))) { await file.body.cancel(); return fail("gone", 404); }
  await writeJSON(env, `opened-${id}.json`, { at: now() });
  const { readable, writable } = new FixedLengthStream(file.size);
  const sent = file.body.pipeTo(writable).catch(() => {});
  ctx.waitUntil(sent.then(() => env.VAULT.delete([`${FOLDER}link-${id}.json`, `${FOLDER}link-${id}.bin`])));
  return new Response(readable, { headers: { ...SAFE, "Content-Type": "application/octet-stream" } });
}

/** Takes one phone's encrypted answer to a QR code, for the Mac to pick up. */
async function phone(request, env, id) {
  const invite = await readJSON(env, `phone-${id}.json`);
  if (!invite || !(invite.expires > now())) return fail("gone", 404);
  if (Number(request.headers.get("Content-Length") ?? 0) > PHONE_LIMIT) return fail("too_large", 413);
  const data = await request.arrayBuffer();
  if (data.byteLength > PHONE_LIMIT || data.byteLength < 28) return fail("too_large", 413);
  // The same answer may come again, in case ours got lost.
  if (!(await once(env, `phone ${id}`).claim(await sha(data)))) return fail("gone", 404);
  await env.VAULT.put(`${FOLDER}phone-${id}.bin`, data);
  return json({});
}

/** The open questions for a phone. The id is the secret: it comes from a key only the phone and the Mac have. */
async function questions(env, id) {
  const file = await env.VAULT.get(`${FOLDER}ask-${id}.bin`);
  return file ? new Response(file.body, { headers: { ...SAFE, "Content-Type": "application/octet-stream" } }) : fail("not_found", 404);
}

/** Takes an answer for the Mac to pick up. The Mac checks who signed it. */
async function reply(request, env, id, question) {
  if (!(await env.VAULT.head(`${FOLDER}ask-${id}.bin`))) return fail("not_found", 404);
  // The Mac takes answers away within seconds, so this many only pile up when something is wrong.
  if ((await env.VAULT.list({ prefix: `${FOLDER}reply-${id}-`, limit: REPLIES })).objects.length >= REPLIES) return fail("too_many", 429);
  if (Number(request.headers.get("Content-Length") ?? 0) > PHONE_LIMIT) return fail("too_large", 413);
  const data = await request.arrayBuffer();
  if (data.byteLength > PHONE_LIMIT || data.byteLength < 28) return fail("too_large", 413);
  await env.VAULT.put(`${FOLDER}reply-${id}-${question}.bin`, data);
  return json({});
}

/** Every night: links past their date, opened ones that were left, old QR codes for phones, old questions and answers, unused serials past their date, mail after 30 days, and changes of devices that were cut off. */
async function clean(env) {
  const gone = [];
  for await (const { name } of list(env, "link-")) {
    if (!name.endsWith(".json")) continue;
    const id = name.slice(5, -5), link = await readJSON(env, name);
    if (!link || !(link.expires > now()) || (await env.VAULT.head(`${FOLDER}opened-${id}.json`))) gone.push(name, `link-${id}.bin`);
  }
  for await (const { name } of list(env, "phone-")) if (name.endsWith(".json") && !((await readJSON(env, name))?.expires > now() - DAY)) gone.push(name, name.replace(/json$/, "bin"));
  // A question is open for a day at most.
  for (const kind of ["ask-", "reply-"]) for await (const { name, at } of list(env, kind)) if (at < now() - 2 * DAY) gone.push(name);
  for await (const { name } of list(env, "opened-")) if ((await readJSON(env, name))?.at < now() - 30 * DAY) gone.push(name);
  for await (const { name } of list(env, "serial-")) {
    if (!((await readJSON(env, name))?.expires > now()) && !(await env.VAULT.head(`${FOLDER}used-${name.slice(7)}`))) gone.push(name);
  }
  // Only the mails, not mail-key.json, which stays while the inbox is on.
  for await (const { name, at } of list(env, "mail-")) if (name.endsWith(".bin") && at < now() - 30 * DAY) gone.push(name);
  const left = [];
  for await (const { name } of list(env, "")) if (name.endsWith(".passrat-changes")) left.push(name);
  if (left.length) {
    const live = new Set();
    for await (const { name } of list(env, "used-")) if (await env.VAULT.head(`${FOLDER}serial-${name.slice(5)}`)) live.add((await readJSON(env, name))?.device);
    gone.push(...left.filter((name) => !live.has(name.slice(0, 36))));
  }
  for (let i = 0; i < gone.length; i += 500) await env.VAULT.delete(gone.slice(i, i + 500).map((name) => FOLDER + name));
}

export default {
  async fetch(request, env, ctx) {
    const { pathname } = new URL(request.url), route = `${request.method} ${pathname}`;
    if (env.LIMIT && !(await env.LIMIT.limit({ key: request.headers.get("CF-Connecting-IP") ?? "" })).success) return fail("slow_down", 429);
    try {
      let match;
      if (route === "POST /v1/redeem") return await redeem(request, env);
      if (route === "GET /v1/files") return await files(request, env);
      if ((match = route.match(/^GET \/v1\/files\/([0-9a-z_.-]{1,120})$/))) return await files(request, env, match[1]);
      if (route === "PUT /v1/card") return await card(request, env);
      if (route === "PUT /v1/changes") return await changes(request, env);
      if ((match = route.match(/^POST \/v1\/links\/([0-9a-f]{32})$/))) return await open(env, ctx, match[1]);
      if ((match = route.match(/^GET \/l\/([0-9a-f]{32})$/))) return page(SAFE);
      if ((match = route.match(/^PUT \/v1\/phone\/([0-9a-f]{32})$/))) return await phone(request, env, match[1]);
      if ((match = route.match(/^GET \/v1\/ask\/([0-9a-f]{32})$/))) return await questions(env, match[1]);
      if ((match = route.match(/^PUT \/v1\/ask\/([0-9a-f]{32})\/([0-9a-f-]{36})$/)) && UUID.test(match[2])) return await reply(request, env, match[1], match[2]);
      const alerts = phonePage(route, SAFE);
      if (alerts) return alerts;
      return fail("not_found", 404);
    } catch { return fail("failed", 500); } // no details, and nothing in a log
  },
  async email(message, env) { await takeMail(message, env); },
  async scheduled(_, env, ctx) { ctx.waitUntil(clean(env)); },
};
