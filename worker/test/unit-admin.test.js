// The owner's admin page, the parts the other admin test doesn't reach: long lists, damaged files, sizes and odd requests.
import assert from "node:assert/strict";
import { test } from "node:test";
import admin from "../src/admin.js";
import { bucket, hexId } from "./unit-support.js";

const site = "https://passrat-admin.example.workers.dev", team = "made-up", aud = "a".repeat(64);
const b64 = (data) => Buffer.from(typeof data === "string" ? data : JSON.stringify(data)).toString("base64url");
const real = await crypto.subtle.generateKey({ name: "RSASSA-PKCS1-v1_5", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" }, true, ["sign", "verify"]);
globalThis.fetch = async () => Response.json({ keys: [{ ...(await crypto.subtle.exportKey("jwk", real.publicKey)), kid: "k1" }] });
async function login() {
  const now = Math.floor(Date.now() / 1000);
  const text = `${b64({ alg: "RS256", kid: "k1" })}.${b64({ iss: `https://${team}.cloudflareaccess.com`, aud: [aud], exp: now + 60, nbf: now - 5, email: "x" })}`;
  return `${text}.${Buffer.from(await crypto.subtle.sign("RSASSA-PKCS1-v1_5", real.privateKey, Buffer.from(text))).toString("base64url")}`;
}
const ask = async (VAULT, path = "/", { token, method = "GET", body, origin = site, headers = {} } = {}) =>
  admin.fetch(new Request(site + path, { method, body, headers: { ...(token ? { "Cf-Access-Jwt-Assertion": token } : {}), ...(method === "POST" ? { Origin: origin } : {}), ...headers } }), { VAULT, ACCESS_TEAM: team, ACCESS_AUD: aud });
const put = (vault, name, value) => vault.put("passrat/" + name, typeof value === "string" || Buffer.isBuffer(value) ? value : JSON.stringify(value));

test("a long list of files is read to the end before the page is drawn", async () => {
  const vault = bucket({ pageSize: 2 }), links = Array.from({ length: 3 }, () => hexId(16));
  for (const id of links) { await put(vault, `link-${id}.json`, { expires: 2000000000 }); await put(vault, `link-${id}.bin`, "x".repeat(10)); }
  await put(vault, `serial-${"1".repeat(64)}.json`, { expires: 2000000000, owner: "o" });
  const page = await (await ask(vault, "/", { token: await login() })).text();
  for (const id of links) assert.ok(page.includes(id.slice(0, 6).toUpperCase()), "every link is in the list");
  assert.ok(page.includes("Unused serial keys") && page.includes("111111"));
});

test("a damaged file is shown as unknown, and the rest of the page still works", async () => {
  const vault = bucket(), id = hexId(16), dead = hexId(16);
  await put(vault, `link-${id}.json`, { expires: 2000000000 }); await put(vault, `link-${id}.bin`, "x");
  await put(vault, `link-${dead}.json`, "not json"); await put(vault, `used-${"6".repeat(64)}.json`, "not json");
  const answer = await ask(vault, "/", { token: await login() }), page = await answer.text();
  assert.equal(answer.status, 200);
  assert.ok(page.includes(id.slice(0, 6).toUpperCase()) && page.includes(dead.slice(0, 6).toUpperCase()));
  assert.ok(page.includes("unknown"), "a time that can't be read shows as unknown");
});

test("sizes are shown in kB and MB", async () => {
  const vault = bucket(), id = hexId(16), other = hexId(16);
  await put(vault, `link-${id}.json`, { expires: 2000000000 }); await put(vault, `link-${id}.bin`, Buffer.alloc(1_500_000));
  await put(vault, `link-${other}.json`, { expires: 2000000000 });
  const page = await (await ask(vault, "/", { token: await login() })).text();
  assert.ok(page.includes("1.5 MB"), "a big file is in MB");
  assert.ok(page.includes("0 kB"), "a link with no file is zero");
});

test("a page that isn't the admin page is not found, and a form that can't be read is a failure", async () => {
  const vault = bucket(), token = await login(), serial = "1".repeat(64);
  await put(vault, `serial-${serial}.json`, { expires: 2000000000, owner: "o" });
  const missing = await ask(vault, "/nothing", { token });
  assert.equal(missing.status, 404); assert.equal(await missing.text(), "Not found.");
  const broken = await ask(vault, "/end", { token, method: "POST", body: JSON.stringify({ kind: "serial", id: serial }), headers: { "Content-Type": "application/json" } });
  assert.equal(broken.status, 500); assert.equal(await broken.text(), "That didn't work. Try again.");
  assert.ok(vault.files.has(`passrat/serial-${serial}.json`), "and nothing was cut off");
});
