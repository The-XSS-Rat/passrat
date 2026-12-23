// The admin page with a made-up bucket and a made-up Access login.
import assert from "node:assert/strict";
import { test } from "node:test";
import admin from "../src/admin.js";

const site = "https://passrat-admin.example.workers.dev", team = "made-up", aud = "a".repeat(64);
const b64 = (data) => Buffer.from(typeof data === "string" ? data : JSON.stringify(data)).toString("base64url");
const make = () => crypto.subtle.generateKey({ name: "RSASSA-PKCS1-v1_5", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" }, true, ["sign", "verify"]);
const real = await make(), other = await make();
globalThis.fetch = async (url) => {
  assert.equal(String(url), `https://${team}.cloudflareaccess.com/cdn-cgi/access/certs`);
  return Response.json({ keys: [{ ...(await crypto.subtle.exportKey("jwk", real.publicKey)), kid: "k1" }] });
};
async function login({ key = real, head = {}, ...claims } = {}) {
  const now = Math.floor(Date.now() / 1000);
  const text = `${b64({ alg: "RS256", kid: "k1", ...head })}.${b64({ iss: `https://${team}.cloudflareaccess.com`, aud: [aud], exp: now + 60, nbf: now - 5, email: "x", ...claims })}`;
  return `${text}.${Buffer.from(await crypto.subtle.sign("RSASSA-PKCS1-v1_5", key.privateKey, Buffer.from(text))).toString("base64url")}`;
}

const serial = "1".repeat(64), unused = "2".repeat(64), link = "3".repeat(32), device = "dddddddd-0000-4000-8000-000000000000";
function bucket() {
  const files = new Map(Object.entries({
    [`serial-${serial}.json`]: `{"expires":2000000000,"owner":"o"}`, [`used-${serial}.json`]: `{"device":"${device}","at":1800000000,"seen":1800003600}`, [`serial-${unused}.json`]: `{"expires":2000000000}`,
    [`link-${link}.json`]: `{"expires":2000000000}`, [`link-${link}.bin`]: "x".repeat(5000), [`opened-${"4".repeat(32)}.json`]: `{"at":1800000500}`,
    [`used-${"5".repeat(64)}.json`]: `{"device":"<script>alert(1)</script>","at":1}`, "a_b.passrat-sync": "sealed-vault", "f.passrat-file": "sealed-file",
  }).map(([name, text]) => ["passrat/" + name, text]));
  const read = [];
  return { files, read,
    list: async () => ({ objects: [...files].map(([key, text]) => ({ key, size: text.length })), truncated: false }),
    get: async (key) => { read.push(key); return files.has(key) ? { json: async () => JSON.parse(files.get(key)) } : null; },
    delete: async (keys) => { for (const key of [keys].flat()) files.delete(key); } };
}
const ask = async (VAULT, path = "/", { token, method = "GET", body, origin = site, env = {} } = {}) =>
  admin.fetch(new Request(site + path, { method, body, headers: { ...(token ? { "Cf-Access-Jwt-Assertion": token } : {}), ...(method === "POST" ? { Origin: origin } : {}) } }), { VAULT, ACCESS_TEAM: team, ACCESS_AUD: aud, ...env });

test("only a login that Access signed for this page gets in", async () => {
  const vault = bucket(), good = await login();
  const bad = [undefined, "x", "a.b.c", good.slice(0, -8) + "AAAAAAAA", good + ".x", await login({ key: other }), await login({ aud: ["b"] }), await login({ iss: "https://evil.cloudflareaccess.com" }),
    await login({ exp: 1 }), await login({ exp: undefined }), await login({ nbf: 4e9 }), await login({ head: { alg: "none" } }), await login({ head: { alg: "HS256" } }), await login({ head: { kid: "k2" } })];
  for (const token of bad) assert.equal((await ask(vault, "/", { token })).status, 403, token);
  for (const env of [{ ACCESS_AUD: "" }, { ACCESS_TEAM: "" }, { ACCESS_TEAM: undefined, ACCESS_AUD: undefined }, { ACCESS_TEAM: "evil.example/x?" }]) assert.equal((await ask(vault, "/", { token: good, env })).status, 403);
  assert.deepEqual(vault.read, [], "nothing is read before the login is checked");
  assert.equal((await ask(vault, "/", { token: good })).status, 200);
});

test("the page shows codes and never reads the vault", async () => {
  const vault = bucket(), answer = await ask(vault, "/", { token: await login() }), text = await answer.text();
  for (const part of ["111111", "222222", "333333", "444444", "DDDDDD", "2027-01-15"]) assert.ok(text.includes(part), part);
  assert.ok(!text.includes("<script"), "nothing from the bucket becomes part of the page");
  assert.ok(!vault.read.some((name) => /sync|passrat-file|\.bin|passrat-pc|passrat-mac/.test(name)));
  assert.match(answer.headers.get("content-security-policy"), /default-src 'none'/);
});

test("cut off and cancel, but not from another site", async () => {
  const vault = bucket(), token = await login(), form = (kind, id) => new URLSearchParams({ kind, id });
  for (const origin of ["https://evil.example", "null"]) assert.equal((await ask(vault, "/end", { token, method: "POST", body: form("serial", serial), origin })).status, 403);
  for (const [kind, id] of [["serial", "../a_b"], ["link", serial], ["used", serial], ["constructor", "x"], ["serial", ""]]) assert.equal((await ask(vault, "/end", { token, method: "POST", body: form(kind, id) })).status, 400);
  assert.equal(vault.files.size, 9);
  assert.equal((await ask(vault, "/end", { token, method: "POST", body: form("serial", serial) })).status, 303);
  assert.equal((await ask(vault, "/end", { token, method: "POST", body: form("link", link) })).status, 303);
  assert.ok(!vault.files.has(`passrat/serial-${serial}.json`) && !vault.files.has(`passrat/link-${link}.bin`) && !vault.files.has(`passrat/link-${link}.json`));
  assert.equal(vault.files.size, 6);
  assert.match(await (await ask(vault, "/", { token })).text(), /<td>Cut off<\/td>/);
});
