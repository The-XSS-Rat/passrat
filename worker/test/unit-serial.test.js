// Serial keys, the PC tokens they give, and what a PC may read, leave and send, with made-up data.
import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { test } from "node:test";
import { assertSafe, bucket, has, makeEnv, makeSerial, put, read, readJSON, redeemSerial, send, sha, soon } from "./unit-support.js";

test("a serial works once, and only for the PC that got it", async () => {
  const env = makeEnv(), { access, owner } = await makeSerial(env), device = randomUUID();
  const all = await Promise.all(Array.from({ length: 8 }, (_, i) => redeemSerial(env, access, i ? randomUUID() : device)));
  const winners = all.filter((a) => a.status === 200);
  assert.equal(winners.length, 1, "of eight PCs at once, one gets the serial");
  assert.deepEqual(all.filter((a) => a.status !== 200).map((a) => a.status), Array(7).fill(403));
  const first = await winners[0].json();
  assert.equal(first.owner, owner); assert.equal(first.proof, "cHJvb2Y=");
  const { device: winner } = await readJSON(env, `used-${sha(Buffer.from(access, "base64"))}.json`);
  assert.equal(winner, device, "the PC that was first keeps it");
  const second = await (await redeemSerial(env, access, winner)).json();
  assert.equal((await send(env, "GET", "/v1/files", { token: first.token })).status, 401, "a new token replaces the old one");
  assert.equal((await send(env, "GET", "/v1/files", { token: second.token })).status, 200);
});

test("a serial is refused alike when the key, the PC or the date is wrong", async () => {
  const env = makeEnv(), good = await makeSerial(env), old = await makeSerial(env, { expires: 1 }), gone = await makeSerial(env), mac = randomUUID(), family = await makeSerial(env, { macs: [mac] });
  await env.VAULT.delete("passrat/serial-" + gone.id + ".json");
  const cases = [
    [randomBytes(32).toString("base64"), randomUUID(), "unknown key"],
    [old.access, randomUUID(), "unused and past its date"],
    [gone.access, randomUUID(), "cancelled"],
    [good.access, good.owner, "the owner's own Mac"],
    [family.access, mac, "a Mac already on the list"],
    [good.access, "../x", "a device id that isn't an id"],
    [good.access, 42, "a device id that isn't text"],
    [randomBytes(31).toString("base64"), randomUUID(), "a key of the wrong size"],
    ["%", randomUUID(), "a key that isn't base64"],
    [null, null, "nothing"],
  ];
  for (const [access, device, why] of cases) {
    const answer = await redeemSerial(env, access, device);
    assert.equal(answer.status, 403, why); assert.deepEqual(await answer.json(), { error: "bad_serial" }, why); assertSafe(assert, answer);
  }
  assert.equal((await send(env, "POST", "/v1/redeem", { body: "not json" })).status, 403, "not JSON");
  assert.equal((await send(env, "POST", "/v1/redeem", { body: "{}" })).status, 403, "JSON without a key");
  assert.equal((await send(env, "POST", "/v1/redeem", { body: JSON.stringify({ access: good.access, device: randomUUID() }), headers: { "Content-Length": "1001" } })).status, 413, "a request that says it is over 1000 bytes is refused before it is read");
  assert.equal((await redeemSerial(env, good.access, randomUUID())).status, 200, "none of those used the serial up");
});

test("a PC that redeemed a serial may ask again after its date, so a lost answer can be fetched", async () => {
  const env = makeEnv(), { access, id } = await makeSerial(env), device = randomUUID();
  assert.equal((await redeemSerial(env, access, device)).status, 200);
  await put(env, `serial-${id}.json`, { expires: 1, owner: "o", macs: [] });
  assert.equal((await redeemSerial(env, access, randomUUID())).status, 403, "another PC can't");
  const again = await redeemSerial(env, access, device);
  assert.equal(again.status, 200); assert.equal((await again.json()).owner, "o");
});

test("a device id can't be used for two serials, and a refused try doesn't use the serial up", async () => {
  const env = makeEnv(), a = await makeSerial(env), b = await makeSerial(env), device = randomUUID(), other = randomUUID();
  assert.equal((await redeemSerial(env, a.access, device)).status, 200);
  assert.equal((await redeemSerial(env, b.access, device)).status, 403);
  assert.equal((await redeemSerial(env, b.access, other)).status, 200);
});

test("a token works only while its serial is still there, and only as the latest one", async () => {
  const env = makeEnv(), { access, id } = await makeSerial(env), device = randomUUID();
  const { token } = await (await redeemSerial(env, access, device)).json();
  assert.equal((await send(env, "GET", "/v1/files")).status, 401, "no token");
  assert.equal((await send(env, "GET", "/v1/files", { token: token.slice(0, -1) + (token.endsWith("0") ? "1" : "0") })).status, 401, "wrong token");
  assert.equal((await send(env, "GET", "/v1/files", { token: token.slice(0, -2) })).status, 401, "too short");
  assert.equal((await send(env, "GET", "/v1/files", { token: "z" + token.slice(1) })).status, 401, "id isn't hex");
  assert.equal((await send(env, "GET", "/v1/files", { token: "a".repeat(64) + "." + "b".repeat(64) })).status, 401, "a serial that was never redeemed");
  assert.equal((await send(env, "GET", "/v1/files", { token })).status, 200);
  await env.VAULT.delete("passrat/serial-" + id + ".json");
  assert.equal((await send(env, "GET", "/v1/files", { token })).status, 401, "cut off at once");
  assert.equal((await redeemSerial(env, access, device)).status, 403, "and it can't come back");
});

test("a PC lists and reads only its own files, and a saved file by its id", async () => {
  const env = makeEnv(), { access, id, owner } = await makeSerial(env), device = randomUUID(), other = randomUUID(), mac = randomUUID();
  const { token } = await (await redeemSerial(env, access, device)).json();
  const mine = [`${owner}_${device}.passrat-sync`, `${mac}_${device}.passrat-sync`, `${owner}.passrat-mac`];
  for (const name of [...mine, `${owner}_${other}.passrat-sync`, `${device}_${owner}.passrat-sync`, `${mac}.passrat-mac`]) await put(env, name, name);
  const listed = (await (await send(env, "GET", "/v1/files", { token })).json()).files;
  assert.deepEqual(listed.map((f) => f.name).sort(), [...mine].sort());
  for (const name of [`${owner}_${other}.passrat-sync`, `${mac}.passrat-mac`, `serial-${id}.json`, `x_${device}.passrat-sync`, `..%2f${owner}.passrat-mac`, `${owner}_${device}.passrat-sync.bak`])
    assert.equal((await send(env, "GET", "/v1/files/" + name, { token })).status, 404, name);
  const one = await send(env, "GET", `/v1/files/${mine[0]}`, { token });
  assert.equal(one.status, 200); assert.equal(await one.text(), mine[0]); assert.equal(one.headers.get("content-type"), "application/octet-stream"); assertSafe(assert, one);
  assert.equal(one.headers.get("etag"), listed.find((f) => f.name === mine[0]).tag);
  assert.equal((await send(env, "GET", `/v1/files/${mine[0]}`, { token, headers: { "If-None-Match": one.headers.get("etag") } })).status, 304, "unchanged files are not sent again");
  const saved = `${randomUUID()}.passrat-file`;
  await put(env, saved, "sealed");
  assert.equal(await (await send(env, "GET", "/v1/files/" + saved, { token })).text(), "sealed", "a saved file, for anyone with its id");
  assert.ok(!(await (await send(env, "GET", "/v1/files", { token })).text()).includes("passrat-file"), "but it isn't listed");
  assert.equal((await send(env, "GET", "/v1/files/" + saved)).status, 401);
});

test("a device lists and reads its own copies of the mail, and nothing else of the inbox", async () => {
  const env = makeEnv(), { access } = await makeSerial(env), device = randomUUID(), other = randomUUID(), mail = randomBytes(16).toString("hex"), next = randomBytes(16).toString("hex");
  const { token } = await (await redeemSerial(env, access, device)).json();
  const mine = [`mail-${mail}-${device}.bin`, `mail-${next}-${device}.bin`];
  const hidden = [`mail-${mail}.bin`, "mail-key.json", `mail-${mail}-${other}.bin`, `mail-${mail.slice(1)}-${device}.bin`, `mail-${mail}0-${device}.bin`, `mail-${mail.slice(1)}g-${device}.bin`,
    `mail-${mail}-${device}.json`, `mail-${mail}-${device}.bin.bak`, `post-${mail}-${device}.bin`, `mail-${mail}_${device}.bin`, `mail-${other}-${device}.bin`];
  for (const name of [...mine, ...hidden]) await put(env, name, name);
  const listed = (await (await send(env, "GET", "/v1/files", { token })).json()).files;
  assert.deepEqual(listed.map((f) => f.name).sort(), [...mine].sort());
  for (const name of mine) {
    const one = await send(env, "GET", "/v1/files/" + name, { token });
    assert.equal(one.status, 200); assert.equal(await one.text(), name); assertSafe(assert, one);
  }
  for (const name of hidden) assert.equal((await send(env, "GET", "/v1/files/" + name, { token })).status, 404, name);
  assert.equal((await send(env, "GET", "/v1/files/" + mine[0])).status, 401, "no token, no mail");
});

test("the list walks every page of the bucket", async () => {
  const env = makeEnv({ VAULT: bucket({ pageSize: 2 }) }), { access, owner } = await makeSerial(env), device = randomUUID();
  const { token } = await (await redeemSerial(env, access, device)).json();
  const mine = Array.from({ length: 5 }, () => `${randomUUID()}_${device}.passrat-sync`);
  for (const name of [...mine, `${owner}_${randomUUID()}.passrat-sync`, `${randomUUID()}.passrat-mac`]) await put(env, name, "x");
  const names = (await (await send(env, "GET", "/v1/files", { token })).json()).files.map((f) => f.name);
  assert.deepEqual(names.sort(), [...mine].sort());
});

test("a PC leaves its card under its own name, when the card is its own and not too big", async () => {
  const env = makeEnv(), { access } = await makeSerial(env), device = randomUUID();
  const { token } = await (await redeemSerial(env, access, device)).json();
  const card = JSON.stringify({ id: device, name: "PC" });
  assert.equal((await send(env, "PUT", "/v1/card", { token, body: card })).status, 200);
  assert.equal(await read(env, `${device}.passrat-pc`).then(String), card);
  assert.ok(!(await has(env, `${device}.passrat-mac`)), "never taken for one of the owner's Macs");
  for (const body of [JSON.stringify({ id: randomUUID() }), "not json", "null"]) assert.equal((await send(env, "PUT", "/v1/card", { token, body })).status, 400, body);
  const base = JSON.stringify({ id: device, pad: "" }), fits = JSON.stringify({ id: device, pad: "x".repeat(64 * 1024 - base.length) });
  assert.equal(fits.length, 64 * 1024);
  assert.equal((await send(env, "PUT", "/v1/card", { token, body: fits })).status, 200, "64 KiB is still fine");
  assert.equal((await send(env, "PUT", "/v1/card", { token, body: fits + " " })).status, 413, "one byte more is too much");
  assert.equal((await send(env, "PUT", "/v1/card", { token, body: card, headers: { "Content-Length": "70000" } })).status, 413, "a promised length that is too big is refused");
  assert.equal((await send(env, "PUT", "/v1/card", { body: card })).status, 401, "no token, no card");
});

test("a PC's changes are kept under its own name, up to 256 KiB", async () => {
  const env = makeEnv(), { access } = await makeSerial(env), device = randomUUID();
  const { token } = await (await redeemSerial(env, access, device)).json();
  assert.equal((await send(env, "PUT", "/v1/changes", { token, body: "sealed" })).status, 200);
  assert.equal(await read(env, `${device}.passrat-changes`).then(String), "sealed");
  const full = randomBytes(256 * 1024);
  assert.equal((await send(env, "PUT", "/v1/changes", { token, body: full })).status, 200, "256 KiB is still fine");
  assert.equal((await send(env, "PUT", "/v1/changes", { token, body: Buffer.concat([full, Buffer.from("x")]) })).status, 413);
  assert.equal((await send(env, "PUT", "/v1/changes", { token, body: "sealed", headers: { "Content-Length": "270000" } })).status, 413);
  assert.equal((await send(env, "PUT", "/v1/changes", { body: "sealed" })).status, 401);
  assert.equal((await send(env, "GET", `/v1/files/${device}.passrat-changes`, { token })).status, 404, "a PC can't read its own changes back");
  assert.ok(!(await (await send(env, "GET", "/v1/files", { token })).text()).includes("passrat-changes"), "and they aren't listed");
});

test("a PC's last-seen time is written at most once an hour", async () => {
  const env = makeEnv(), { access, id } = await makeSerial(env), device = randomUUID();
  const { token } = await (await redeemSerial(env, access, device)).json();
  await put(env, `used-${id}.json`, { device, at: 1, seen: 5 });
  await send(env, "GET", "/v1/files", { token });
  const looked = await readJSON(env, `used-${id}.json`);
  assert.equal(looked.device, device); assert.equal(looked.at, 1, "the first time is kept"); assert.ok(Math.abs(looked.seen - Math.floor(Date.now() / 1000)) < 5, "the first look is noted");
  await put(env, `used-${id}.json`, { device, at: 1, seen: 5 });
  await send(env, "GET", "/v1/files", { token });
  assert.deepEqual(await readJSON(env, `used-${id}.json`), { device, at: 1, seen: 5 }, "a second look within the hour doesn't write");
});

test("a Durable Object gives its first caller the claim, and checks a token by its hash", async () => {
  const env = makeEnv(), one = env.ONCE.get("serial x");
  assert.equal(await one.claim("a"), true); assert.equal(await one.claim("b"), false, "the second caller is refused"); assert.equal(await one.claim("a"), true, "the first may ask again");
  assert.equal(await one.check(sha("t")), null, "no token yet");
  await one.setToken(sha("t"));
  assert.equal(await one.check(sha("u")), null, "a wrong token");
  assert.deepEqual(await one.check(sha("t")), { device: "a", note: true }, "the first look is noted");
  assert.deepEqual(await one.check(sha("t")), { device: "a", note: false }, "and not again for an hour");
});

test("a serial with no list of Macs still gives its first PC the answer", async () => {
  const env = makeEnv(), { access, id } = await makeSerial(env);
  await put(env, `serial-${id}.json`, { expires: soon(), owner: randomUUID(), proof: "cHJvb2Y=" });
  assert.equal((await redeemSerial(env, access, randomUUID())).status, 200);
});

test("a PC that lost its last-seen file gets a new one at its next look", async () => {
  const env = makeEnv(), { access, id } = await makeSerial(env), device = randomUUID();
  const { token } = await (await redeemSerial(env, access, device)).json();
  await env.VAULT.delete("passrat/used-" + id + ".json");
  assert.equal((await send(env, "GET", "/v1/files", { token })).status, 200, "the token still works");
  assert.deepEqual(Object.keys(await readJSON(env, `used-${id}.json`)).sort(), ["at", "device", "seen"]);
  assert.equal((await readJSON(env, `used-${id}.json`)).device, device);
});

test("a file of a PC's own that isn't there is not found", async () => {
  const env = makeEnv(), { access, owner } = await makeSerial(env), device = randomUUID();
  const { token } = await (await redeemSerial(env, access, device)).json();
  assert.equal((await send(env, "GET", `/v1/files/${owner}_${device}.passrat-sync`, { token })).status, 404);
});

test("a device's list says when each copy came, in whole seconds", async () => {
  const env = makeEnv(), { access } = await makeSerial(env), device = randomUUID();
  const { token } = await (await redeemSerial(env, access, device)).json();
  const names = ["a", "b"].map((c) => `mail-${c.repeat(32)}-${device}.bin`);
  for (const [i, name] of names.entries()) { await put(env, name, "sealed"); env.VAULT.age("passrat/" + name, i * 3600); }
  const listed = (await (await send(env, "GET", "/v1/files", { token })).json()).files;
  assert.deepEqual(listed.map((f) => Object.keys(f).sort()), [["at", "name", "tag"], ["at", "name", "tag"]]);
  assert.deepEqual(listed.map((f) => f.at), names.map((name) => Math.floor(env.VAULT.files.get("passrat/" + name).uploaded.getTime() / 1000)));
});
