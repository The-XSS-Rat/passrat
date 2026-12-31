// The nightly cleanup: what is past its date goes, and what isn't stays. Made-up files, with their ages set.
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { test } from "node:test";
import { DAY, context, has, hexId, makeEnv, makeSerial, put, redeemSerial, send, soon, worker } from "./unit-support.js";

const ago = (env, name, seconds) => env.VAULT.age("passrat/" + name, seconds);
const night = async (env) => { const ctx = context(); await worker.scheduled({ cron: "17 3 * * *" }, env, ctx); await ctx.done(); };

test("the nightly cleanup removes what is past its date and keeps what is not", async () => {
  const env = makeEnv(), now = Math.floor(Date.now() / 1000);
  const oldLink = hexId(16), freshLink = hexId(16), damagedLink = hexId(16), openedLink = hexId(16);
  for (const id of [oldLink, freshLink, damagedLink, openedLink]) await put(env, `link-${id}.bin`, "sealed");
  await put(env, `link-${oldLink}.json`, { expires: now - 60 });
  await put(env, `link-${freshLink}.json`, { expires: soon() });
  await put(env, `link-${damagedLink}.json`, "not json");
  await put(env, `link-${openedLink}.json`, { expires: soon() }); await put(env, `opened-${openedLink}.json`, { at: now });
  const longPast = hexId(16), justPast = hexId(16), current = hexId(16);
  await put(env, `phone-${longPast}.json`, { expires: now - 2 * DAY }); await put(env, `phone-${longPast}.bin`, "answer");
  await put(env, `phone-${justPast}.json`, { expires: now - 3600 }); await put(env, `phone-${justPast}.bin`, "answer");
  await put(env, `phone-${current}.json`, { expires: soon() }); await put(env, `phone-${current}.bin`, "answer");
  const oldAsk = hexId(16), newAsk = hexId(16);
  await put(env, `ask-${oldAsk}.bin`, "sealed"); await ago(env, `ask-${oldAsk}.bin`, 3 * DAY);
  await put(env, `ask-${newAsk}.bin`, "sealed"); await ago(env, `ask-${newAsk}.bin`, DAY / 2);
  const oldReply = `reply-${newAsk}-${randomUUID()}.bin`, newReply = `reply-${newAsk}-${randomUUID()}.bin`;
  await put(env, oldReply, "sealed"); await ago(env, oldReply, 3 * DAY); await put(env, newReply, "sealed");
  const oldOpened = hexId(16), recentOpened = hexId(16);
  await put(env, `opened-${oldOpened}.json`, { at: now - 31 * DAY }); await put(env, `opened-${recentOpened}.json`, { at: now - DAY });
  const unused = await makeSerial(env, { expires: 1 }), valid = await makeSerial(env), used = await makeSerial(env);
  await redeemSerial(env, used.access, randomUUID());
  await put(env, `serial-${used.id}.json`, { expires: 1, owner: used.owner, macs: [used.owner], proof: "cHJvb2Y=" });
  const damaged = await makeSerial(env);
  await put(env, `serial-${damaged.id}.json`, "not json");
  await night(env);
  const kept = {
    [`link-${oldLink}.json`]: false, [`link-${oldLink}.bin`]: false, [`link-${freshLink}.json`]: true, [`link-${freshLink}.bin`]: true,
    [`link-${damagedLink}.json`]: false, [`link-${damagedLink}.bin`]: false, [`link-${openedLink}.json`]: false, [`link-${openedLink}.bin`]: false, [`opened-${openedLink}.json`]: true,
    [`phone-${longPast}.json`]: false, [`phone-${longPast}.bin`]: false, [`phone-${justPast}.json`]: true, [`phone-${justPast}.bin`]: true, [`phone-${current}.json`]: true, [`phone-${current}.bin`]: true,
    [`ask-${oldAsk}.bin`]: false, [`ask-${newAsk}.bin`]: true, [oldReply]: false, [newReply]: true,
    [`opened-${oldOpened}.json`]: false, [`opened-${recentOpened}.json`]: true,
    [`serial-${unused.id}.json`]: false, [`serial-${valid.id}.json`]: true, [`serial-${used.id}.json`]: true, [`used-${used.id}.json`]: true, [`serial-${damaged.id}.json`]: false,
  };
  for (const [name, stays] of Object.entries(kept)) assert.equal(await has(env, name), stays, name);
});

test("the nightly cleanup keeps changes only for PCs that are still there", async () => {
  const env = makeEnv(), live = await makeSerial(env), cut = await makeSerial(env), liveDevice = randomUUID(), cutDevice = randomUUID();
  await redeemSerial(env, live.access, liveDevice);
  const { token } = await (await redeemSerial(env, cut.access, cutDevice)).json();
  await put(env, `${liveDevice}.passrat-changes`, "sealed"); await put(env, `${cutDevice}.passrat-changes`, "sealed");
  await put(env, `${randomUUID()}.passrat-changes`, "from a PC that never had a serial");
  await env.VAULT.delete("passrat/serial-" + cut.id + ".json");
  await night(env);
  assert.ok(await has(env, `${liveDevice}.passrat-changes`), "a PC that is still there keeps its changes");
  assert.ok(!(await has(env, `${cutDevice}.passrat-changes`)), "a PC that was cut off loses them");
  assert.equal((await send(env, "GET", "/v1/files", { token })).status, 401, "and its token is no good");
});

test("the nightly cleanup deletes in batches of 500, and asks the bucket for nothing when nothing is over", async () => {
  const env = makeEnv(), now = Math.floor(Date.now() / 1000), calls = [];
  const realDelete = env.VAULT.delete;
  env.VAULT.delete = async (keys) => { calls.push([keys].flat().length); return realDelete(keys); };
  await night(env);
  assert.deepEqual(calls, [], "nothing to delete");
  for (let i = 0; i < 501; i++) await put(env, `opened-${hexId(16)}.json`, { at: now - 31 * DAY });
  await night(env);
  assert.deepEqual(calls, [500, 1]);
  assert.equal(env.VAULT.files.size, 0, "all 501 are gone");
});

test("the nightly cleanup removes mail older than 30 days, and never the inbox's key", async () => {
  const env = makeEnv(), old = `mail-${hexId(16)}.bin`, fresh = `mail-${hexId(16)}.bin`;
  await put(env, old, "sealed"); await ago(env, old, 31 * DAY);
  await put(env, fresh, "sealed"); await ago(env, fresh, 29 * DAY);
  await put(env, "mail-key.json", { key: "made up" }); await ago(env, "mail-key.json", 400 * DAY);
  await night(env);
  assert.ok(!(await has(env, old)), "older than 30 days");
  assert.ok(await has(env, fresh), "newer stays");
  assert.ok(await has(env, "mail-key.json"), "the key stays, or the inbox would turn itself off");
});

test("the nightly cleanup removes the devices' copies of mail after 30 days too", async () => {
  const env = makeEnv(), device = "00000000-0000-4000-8000-000000000001", old = `mail-${hexId(16)}-${device}.bin`, fresh = `mail-${hexId(16)}-${device}.bin`;
  await put(env, old, "sealed"); await ago(env, old, 31 * DAY);
  await put(env, fresh, "sealed"); await ago(env, fresh, 29 * DAY);
  await night(env);
  assert.ok(!(await has(env, old)), "older than 30 days");
  assert.ok(await has(env, fresh), "newer stays");
});
