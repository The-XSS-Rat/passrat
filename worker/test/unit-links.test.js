// One-time links: the page that opens them, and the one answer that hands the content out once.
import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { test } from "node:test";
import { page } from "../src/page.js";
import { assertSafe, context, has, hexId, makeEnv, openLink, put, readJSON, sealLink, send } from "./unit-support.js";

const nonceOf = (csp, directive) => csp.match(new RegExp(`${directive} 'nonce-([0-9a-f-]{36})'`))[1];

test("the link page's script and style carry their own nonce, and the policy allows nothing else", async () => {
  const seen = await page({ "Cache-Control": "no-store" });
  assert.equal(seen.headers.get("content-type"), "text/html; charset=utf-8"); assert.equal(seen.headers.get("cache-control"), "no-store");
  const csp = seen.headers.get("content-security-policy"), html = await seen.text(), nonce = nonceOf(csp, "script-src");
  assert.match(csp, /default-src 'none'/); assert.match(csp, /frame-ancestors 'none'/); assert.match(csp, /form-action 'none'/); assert.match(csp, /base-uri 'none'/);
  assert.equal(nonceOf(csp, "style-src"), nonce);
  assert.ok(html.includes(`<script nonce="${nonce}">`) && html.includes(`<style nonce="${nonce}">`), "the nonce is on both tags");
  assert.notEqual(nonceOf((await page({})).headers.get("content-security-policy"), "script-src"), nonce, "each page gets a new nonce");
});

test("the page for a link doesn't show what is inside, and needs no key", async () => {
  const env = makeEnv(), { id } = await sealLink(env, { content: "made-up secret" });
  const shown = await send(env, "GET", "/l/" + id), html = await shown.text();
  assert.equal(shown.status, 200); assertSafe(assert, shown);
  assert.ok(!html.includes("made-up secret") && !html.includes(id), "the content and the id are not in the page");
  assert.equal((await send(env, "GET", "/l/" + hexId(16).slice(1))).status, 404, "not a link id");
  assert.equal((await send(env, "GET", "/l/" + hexId(16) + "/x")).status, 404);
  assert.equal((await send(env, "GET", "/")).status, 404);
});

test("a link's content is handed out once: ten at the same time give one answer", async () => {
  const env = makeEnv(), ctx = context(), link = await sealLink(env, { kind: "text", content: "made-up <b>secret</b> 🐀" });
  const answers = await Promise.all(Array.from({ length: 10 }, () => send(env, "POST", "/v1/links/" + link.id, { ctx })));
  const good = answers.filter((a) => a.status === 200);
  assert.equal(good.length, 1);
  assert.deepEqual(answers.filter((a) => a.status !== 200).map((a) => a.status), Array(9).fill(404));
  const sealed = new Uint8Array(await good[0].arrayBuffer());
  assert.deepEqual(await openLink(sealed, link), { kind: "text", name: "", content: "made-up <b>secret</b> 🐀" });
  assertSafe(assert, good[0]); assert.equal(good[0].headers.get("content-type"), "application/octet-stream");
  await ctx.done();
  assert.ok(!(await has(env, `link-${link.id}.bin`)) && !(await has(env, `link-${link.id}.json`)), "the link is deleted once sent");
  assert.ok(await has(env, `opened-${link.id}.json`), "and it is noted as opened");
  assert.ok((await readJSON(env, `opened-${link.id}.json`)).at > 0, "with the time");
  assert.equal((await send(env, "POST", "/v1/links/" + link.id)).status, 404, "a second try is refused");
});

test("a file link sends the whole file, with the name it was sealed with", async () => {
  const env = makeEnv(), ctx = context(), content = randomBytes(3_000_000), link = await sealLink(env, { kind: "file", name: "notes.txt", content });
  const answer = await send(env, "POST", "/v1/links/" + link.id, { ctx });
  assert.equal(answer.status, 200);
  const opened = await openLink(new Uint8Array(await answer.arrayBuffer()), link);
  assert.equal(opened.kind, "file"); assert.equal(opened.name, "notes.txt"); assert.equal(opened.content, content.toString(), "every byte is there");
  await ctx.done();
});

test("a link that is past its date, cancelled or damaged is gone, and looking at it is not opening it", async () => {
  const env = makeEnv(), old = await sealLink(env, { expires: 1 }), cut = await sealLink(env), damaged = await sealLink(env), none = await sealLink(env);
  await env.VAULT.delete("passrat/link-" + cut.id + ".bin");
  await put(env, `link-${damaged.id}.json`, "not json");
  await env.VAULT.delete("passrat/link-" + none.id + ".json");
  for (const link of [old, cut, damaged, none]) assert.equal((await send(env, "POST", "/v1/links/" + link.id)).status, 404, link.id);
  const fresh = await sealLink(env), looked = await send(env, "GET", "/l/" + fresh.id);
  await looked.text();
  assert.equal((await send(env, "POST", "/v1/links/" + fresh.id)).status, 200, "still open after looking at it");
});

test("a link's files are not sent by a request without the id's full form", async () => {
  const env = makeEnv(), link = await sealLink(env);
  assert.equal((await send(env, "POST", "/v1/links/" + link.id.toUpperCase())).status, 404, "upper case is not an id");
  assert.equal((await send(env, "POST", "/v1/links/" + link.id.slice(1))).status, 404, "a short id");
  assert.equal((await send(env, "GET", "/v1/links/" + link.id)).status, 404, "only POST opens a link");
  assert.ok(await has(env, `link-${link.id}.bin`), "and none of those used it up");
});

test("a link whose download breaks off is still gone, and can't be opened again", async () => {
  const env = makeEnv(), ctx = context(), link = await sealLink(env, { content: "made-up" });
  const answer = await send(env, "POST", "/v1/links/" + link.id, { ctx });
  await answer.body.cancel();
  await ctx.done();
  assert.ok(!(await has(env, `link-${link.id}.bin`)) && !(await has(env, `link-${link.id}.json`)), "the link is deleted anyway");
  assert.ok(await has(env, `opened-${link.id}.json`));
  assert.equal((await send(env, "POST", "/v1/links/" + link.id)).status, 404);
});
