// Phone alerts: the page on the phone, its files, the phone's one answer to a QR code, and the questions and replies.
import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { test } from "node:test";
import icon from "../src/icon.js";
import { phonePage } from "../src/phone.js";
import { assertSafe, has, hexId, makeEnv, put, read, send, soon } from "./unit-support.js";

const headers = { "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer", "X-Robots-Tag": "noindex" };
const nonceOf = (csp, directive) => csp.match(new RegExp(`${directive} 'nonce-([0-9a-f-]{36})'`))[1];

test("the phone page sets its own nonce on its script and style, and says where it may connect", async () => {
  const seen = phonePage("GET /phone", headers), html = await seen.text(), csp = seen.headers.get("content-security-policy"), nonce = nonceOf(csp, "script-src");
  assert.equal(seen.status, 200); assert.equal(seen.headers.get("content-type"), "text/html; charset=utf-8"); assertSafe(assert, seen);
  assert.match(csp, /default-src 'none'/); assert.match(csp, /connect-src 'self'/); assert.match(csp, /frame-ancestors 'none'/);
  assert.equal(nonceOf(csp, "style-src"), nonce);
  assert.ok(html.includes(`<script nonce="${nonce}">`) && html.includes(`<style nonce="${nonce}">`), "the nonce is on both tags");
  assert.ok(html.includes('<link rel="manifest" href="/phone/manifest.json">'), "the page points to its manifest");
});

test("the phone's service worker shows an alert for every push, so Safari keeps the subscription", async () => {
  const seen = phonePage("GET /phone/worker.js", headers), code = await seen.text();
  assert.equal(seen.status, 200); assert.equal(seen.headers.get("content-type"), "text/javascript; charset=utf-8"); assert.equal(seen.headers.get("service-worker-allowed"), "/phone");
  assert.ok(code.includes('addEventListener("push"') && code.includes("showNotification("), "a push always shows something");
  assert.ok(code.includes('addEventListener("notificationclick"'), "tapping the alert opens the page");
});

test("the manifest and the icon are what the Home Screen needs", async () => {
  const manifest = await phonePage("GET /phone/manifest.json", headers);
  assert.equal(manifest.headers.get("content-type"), "application/manifest+json");
  const json = await manifest.json();
  assert.equal(json.start_url, "/phone"); assert.equal(json.scope, "/phone"); assert.equal(json.display, "standalone");
  assert.deepEqual(json.icons, [{ src: "/phone/icon.png", sizes: "192x192", type: "image/png" }]);
  const png = phonePage("GET /phone/icon.png", headers), bytes = Buffer.from(await png.arrayBuffer());
  assert.equal(png.headers.get("content-type"), "image/png"); assertSafe(assert, png);
  assert.deepEqual(bytes.subarray(0, 8), Buffer.from("89504e470d0a1a0a", "hex"), "a PNG");
  assert.equal(bytes.readUInt32BE(16), 192); assert.equal(bytes.readUInt32BE(20), 192);
  assert.deepEqual(bytes, Buffer.from(icon, "base64"));
});

test("only the phone's own addresses give a page, and other routes give nothing", async () => {
  assert.equal(phonePage("GET /phone/other", headers), undefined); assert.equal(phonePage("POST /phone", headers), undefined);
  const env = makeEnv();
  assert.equal((await send(env, "POST", "/phone")).status, 404, "a POST is refused");
  assert.equal((await send(env, "GET", "/phone/worker.js/")).status, 404);
  assert.equal((await send(env, "GET", "/phone")).status, 200);
});

test("the phone's answer is taken once, and only while its QR code is fresh", async () => {
  const env = makeEnv(), id = hexId(16), answer = (body, to = id) => send(env, "PUT", "/v1/phone/" + to, { body });
  assert.equal((await answer(randomBytes(300))).status, 404, "a code nobody made");
  await put(env, `phone-${id}.json`, { expires: 1 });
  assert.equal((await answer(randomBytes(300))).status, 404, "an old code");
  await put(env, `phone-${id}.json`, { expires: soon() });
  assert.equal((await answer(randomBytes(9000))).status, 413, "too big");
  assert.equal((await answer(randomBytes(27))).status, 413, "too small to hold the key and the answer");
  assert.equal((await answer(randomBytes(300), hexId(16))).status, 404, "another code");
  assert.equal((await send(env, "PUT", "/v1/phone/" + id, { body: randomBytes(300), headers: { "Content-Length": "9000" } })).status, 413, "too big by its promise");
  const edge = randomBytes(8192);
  assert.equal((await answer(edge.subarray(0, 28))).status, 200, "the smallest answer");
  assert.equal((await answer(randomBytes(8193))).status, 413);
  const all = Array.from({ length: 6 }, () => randomBytes(300)), answers = await Promise.all(all.map((box) => answer(box)));
  assert.equal(answers.filter((a) => a.status === 200).length, 0, "the first answer already took the code");
  const sent = await answer(edge.subarray(0, 28));
  assert.equal(sent.status, 200, "the same phone may send the same answer again");
  assert.equal((await answer(randomBytes(300))).status, 404, "a different answer is refused");
  assert.deepEqual(await read(env, `phone-${id}.bin`), edge.subarray(0, 28));
});

test("six answers at once give exactly one winner", async () => {
  const env = makeEnv(), id = hexId(16), all = Array.from({ length: 6 }, () => randomBytes(300));
  await put(env, `phone-${id}.json`, { expires: soon() });
  const answers = await Promise.all(all.map((box) => send(env, "PUT", "/v1/phone/" + id, { body: box })));
  const winners = answers.map((a, i) => (a.status === 200 ? i : -1)).filter((i) => i >= 0);
  assert.equal(winners.length, 1);
  assert.deepEqual(await read(env, `phone-${id}.bin`), all[winners[0]]);
});

test("the Mac's open questions are read by whoever has the id, and nothing else", async () => {
  const env = makeEnv(), id = hexId(16), question = randomUUID(), replies = (to = id, q = question, body = randomBytes(300)) => send(env, "PUT", `/v1/ask/${to}/${q}`, { body });
  assert.equal((await send(env, "GET", "/v1/ask/" + id)).status, 404, "nothing is open");
  assert.equal((await replies()).status, 404, "nothing to answer");
  const sealed = randomBytes(200);
  await put(env, `ask-${id}.bin`, sealed);
  const shown = await send(env, "GET", "/v1/ask/" + id);
  assert.equal(shown.status, 200); assert.deepEqual(Buffer.from(await shown.arrayBuffer()), sealed); assert.equal(shown.headers.get("content-type"), "application/octet-stream"); assertSafe(assert, shown);
  assert.equal((await send(env, "GET", "/v1/ask/" + hexId(16).slice(1))).status, 404, "an id that isn't one");
  assert.equal((await send(env, "GET", `/v1/ask/${id}/${question}`)).status, 404, "a reply can't be read");
});

test("a reply is kept for the Mac, with the same size rules, and at most twenty pile up", async () => {
  const env = makeEnv(), id = hexId(16), questions = Array.from({ length: 22 }, () => randomUUID()), reply = (q, body = randomBytes(300)) => send(env, "PUT", `/v1/ask/${id}/${q}`, { body });
  await put(env, `ask-${id}.bin`, "open");
  assert.equal((await reply(questions[0], randomBytes(9000))).status, 413);
  assert.equal((await reply(questions[0], randomBytes(27))).status, 413);
  assert.equal((await send(env, "PUT", `/v1/ask/${id}/${questions[0]}`, { body: randomBytes(300), headers: { "Content-Length": "9000" } })).status, 413);
  assert.equal((await send(env, "PUT", `/v1/ask/${id}/${questions[0]}`, { body: "x".repeat(10) })).status, 413);
  for (const bad of [`${id}/${"a".repeat(36)}`, `${id}/${questions[0]}/x`, `${id.slice(1)}/${questions[0]}`]) assert.equal((await send(env, "PUT", "/v1/ask/" + bad, { body: randomBytes(300) })).status, 404, bad);
  const sealed = randomBytes(300);
  assert.equal((await reply(questions[0], sealed)).status, 200);
  assert.deepEqual(await read(env, `reply-${id}-${questions[0]}.bin`), sealed);
  for (let i = 1; i < 19; i++) await put(env, `reply-${id}-${questions[i]}.bin`, "x");
  assert.equal((await reply(questions[19])).status, 200, "the twentieth still fits");
  assert.equal((await reply(questions[20])).status, 429, "one more is too many");
  assert.equal((await send(env, "PUT", `/v1/ask/${id}/${questions[21]}`, { body: randomBytes(300) })).status, 429);
});

test("a reply for a question is found for the Mac under that question", async () => {
  const env = makeEnv(), id = hexId(16), q = randomUUID();
  await put(env, `ask-${id}.bin`, "open");
  assert.equal((await send(env, "PUT", `/v1/ask/${id}/${q}`, { body: randomBytes(300) })).status, 200);
  assert.ok(await has(env, `reply-${id}-${q}.bin`));
  assert.equal(await has(env, `reply-${id}-${randomUUID()}.bin`), false, "no other question has one");
});

test("the bucket list used for replies only counts this phone's replies", async () => {
  const env = makeEnv(), id = hexId(16), other = hexId(16);
  await put(env, `ask-${id}.bin`, "open");
  for (let i = 0; i < 20; i++) await put(env, `reply-${other}-${randomUUID()}.bin`, "x");
  assert.equal((await send(env, "PUT", `/v1/ask/${id}/${randomUUID()}`, { body: randomBytes(300) })).status, 200, "another phone's replies don't count");
});
