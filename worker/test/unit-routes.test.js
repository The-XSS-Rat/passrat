// The Worker's front door: the rate limit, the routes and methods it knows, and what every answer says.
import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { test } from "node:test";
import { allow, assertSafe, bucket, deny, hexId, makeEnv, makeSerial, send } from "./unit-support.js";

test("a rate limit is kept per address, and one address that uses it up is slowed down", async () => {
  const keys = [];
  const env = makeEnv({ LIMIT: { limit: async ({ key }) => { keys.push(key); return { success: key !== "192.0.2.9" }; } } });
  const slowed = await send(env, "GET", "/phone", { address: "192.0.2.9" });
  assert.equal(slowed.status, 429); assert.deepEqual(await slowed.json(), { error: "slow_down" }); assertSafe(assert, slowed);
  assert.equal((await send(env, "GET", "/phone", { address: "192.0.2.1" })).status, 200, "another address is not slowed down");
  assert.deepEqual(keys, ["192.0.2.9", "192.0.2.1"]);
  assert.equal((await send(makeEnv({ LIMIT: deny }), "POST", "/v1/redeem", { body: "{}" })).status, 429, "the limit covers every route");
  assert.equal((await send(makeEnv({ LIMIT: allow }), "GET", "/phone")).status, 200);
  assert.equal((await send(makeEnv(), "GET", "/phone")).status, 200, "without a limiter nothing is slowed");
});

test("unknown routes and wrong methods are refused with not_found, and nothing is changed", async () => {
  const env = makeEnv(), id = hexId(16), tokenLike = randomBytes(64).toString("hex");
  const cases = [
    ["GET", "/"], ["GET", "/v1/nothing"], ["GET", "/v1/redeem"], ["PUT", "/v1/redeem"], ["POST", "/v1/files"], ["DELETE", "/v1/files"],
    ["POST", "/v1/card"], ["GET", "/v1/card"], ["GET", "/v1/changes"], ["POST", "/v1/changes"],
    ["GET", "/v1/links/" + id], ["GET", "/v1/phone/" + id], ["POST", "/v1/phone/" + id], ["PUT", "/v1/phone/" + id.toUpperCase()],
    ["GET", "/v1/ask/" + id + "/" + randomUUID()], ["PUT", "/v1/ask/" + id], ["PUT", "/v1/ask/" + id + "/not-a-uuid-at-all-0000000000000000000"],
    ["GET", "/l/" + id.toUpperCase()], ["GET", "/l/" + id + "/extra"], ["GET", "/phone/unknown.js"], ["GET", "/v1/files/" + "a".repeat(121)],
    ["GET", "/v1/files/" + tokenLike + "/..."],
  ];
  for (const [method, path] of cases) {
    const answer = await send(env, method, path, { token: tokenLike });
    assert.equal(answer.status, 404, method + " " + path); assert.deepEqual(await answer.json(), { error: "not_found" }, method + " " + path); assertSafe(assert, answer);
  }
  assert.equal(env.VAULT.files.size, 0, "a wrong route writes nothing");
});

test("a bad token is refused the same way on every route that needs one", async () => {
  const env = makeEnv(), { access } = await makeSerial(env), device = randomUUID();
  const { token } = await (await send(env, "POST", "/v1/redeem", { body: JSON.stringify({ access, device }) })).json();
  const bad = token.slice(0, -1) + (token.endsWith("0") ? "1" : "0");
  for (const [method, path, body] of [["GET", "/v1/files"], ["GET", "/v1/files/x.passrat-sync"], ["PUT", "/v1/card", "{}"], ["PUT", "/v1/changes", "x"]]) {
    for (const sent of [undefined, bad]) {
      const answer = await send(env, method, path, { token: sent, body });
      assert.equal(answer.status, 401, method + " " + path); assert.deepEqual(await answer.json(), { error: "cut_off" });
    }
  }
});

test("a failure gives only a generic answer, and nothing from the bucket", async () => {
  const env = makeEnv({ VAULT: { ...bucket(), get: async () => { throw new Error("made-up detail: serial-0000"); } } });
  const answer = await send(env, "POST", "/v1/redeem", { body: JSON.stringify({ access: randomBytes(32).toString("base64"), device: randomUUID() }) });
  const text = await answer.text();
  assert.equal(answer.status, 500); assert.equal(text, JSON.stringify({ error: "failed" })); assertSafe(assert, answer);
  assert.ok(!text.includes("made-up detail"));
});

test("every answer, pages and files included, says not to be kept or indexed", async () => {
  const env = makeEnv(), id = hexId(16);
  await env.VAULT.put("passrat/ask-" + id + ".bin", "x");
  for (const [method, path] of [["GET", "/phone"], ["GET", "/phone/worker.js"], ["GET", "/phone/manifest.json"], ["GET", "/phone/icon.png"], ["GET", "/v1/ask/" + id], ["POST", "/v1/redeem"], ["GET", "/v1/files"], ["GET", "/nothing"]]) {
    const answer = await send(env, method, path, { body: method === "POST" ? "{}" : undefined });
    assertSafe(assert, answer); await answer.arrayBuffer();
  }
});
