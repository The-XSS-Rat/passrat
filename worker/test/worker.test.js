// Runs the Worker on this Mac with made-up data. Set BROWSER and PLAYWRIGHT to also open a link in a real browser.
import assert from "node:assert/strict";
import { createHash, randomBytes, randomUUID, webcrypto } from "node:crypto";
import { readFile, writeFile } from "node:fs/promises";
import { createRequire } from "node:module";
import { after, before, beforeEach, test } from "node:test";
import { createTestHarness } from "wrangler";

let server, url, vault, address = "192.0.2.1", tests = 1;
const soon = () => Math.floor(Date.now() / 1000) + 600, sha = (data) => createHash("sha256").update(data).digest("hex");
const put = (name, value) => vault.put("passrat/" + name, typeof value === "string" || Buffer.isBuffer(value) ? value : JSON.stringify(value));
const has = async (name) => !!(await vault.head("passrat/" + name));
const ask = (method, path, { token, body, headers = {} } = {}) =>
  fetch(new URL(path, url), { method, body, headers: { "CF-Connecting-IP": address, ...headers, ...(token ? { Authorization: "Bearer " + token } : {}) } });

before(async () => {
  server = createTestHarness({ workers: [{ configPath: new URL("../wrangler.jsonc", import.meta.url).pathname }] });
  url = (await server.listen()).url;
  vault = (await server.getWorker().getEnv()).VAULT;
});
// Each test has its own address, because together they reach the limit for one.
beforeEach(() => { address = `192.0.2.${++tests}`; });
after(() => server.close());

async function serial(more = {}) {
  const access = randomBytes(32), id = sha(access), owner = randomUUID();
  await put(`serial-${id}.json`, { expires: soon(), owner, macs: [owner], proof: "cHJvb2Y=", ...more });
  return { access: access.toString("base64"), id, owner };
}
const redeem = (access, device) => ask("POST", "/v1/redeem", { body: JSON.stringify({ access, device }) });

test("a browser opens text and a file", { skip: !process.env.BROWSER }, async () => {
  const { chromium } = createRequire(import.meta.url)(process.env.PLAYWRIGHT), browser = await chromium.launch({ executablePath: process.env.BROWSER });
  try {
    const tab = await browser.newPage(), sent = [];
    tab.setDefaultTimeout(5000);
    tab.on("request", (r) => sent.push(r.url()));
    const text = await link("text", "", Buffer.from("made-up <b>secret</b> 🐀")), file = await link("file", "notes.txt", Buffer.from("made-up file"));
    await tab.goto(text.address);
    assert.ok(!tab.url().includes("#"), "the key leaves the address bar");
    await tab.click("#open"); await tab.waitForSelector("#value:not([hidden])");
    assert.equal(await tab.textContent("#value"), "made-up <b>secret</b> 🐀");
    await tab.goto("about:blank"); await tab.goto(text.address); await tab.click("#open"); await tab.waitForFunction(() => document.getElementById("text").textContent.includes("already opened"));
    await tab.goto("about:blank"); await tab.goto(file.address); await tab.click("#open"); await tab.waitForSelector("#save:not([hidden])");
    const [download] = await Promise.all([tab.waitForEvent("download"), tab.click("#save")]);
    assert.equal(download.suggestedFilename(), "notes.txt");
    // One made by PassRat itself.
    const made = JSON.parse(await readFile(new URL("link-example.json", import.meta.url)));
    await put(`link-${made.id}.json`, { expires: soon() }); await put(`link-${made.id}.bin`, Buffer.from(made.file, "base64"));
    await tab.goto("about:blank"); await tab.goto(new URL(`/l/${made.id}#${made.key}`, url).href); await tab.click("#open"); await tab.waitForSelector("#value:not([hidden])");
    assert.equal(await tab.textContent("#value"), made.value);
    const key = text.address.split("#")[1]; assert.ok(!sent.some((address) => address.includes(key) && !address.includes("#")), "the key is never sent");
  } finally { await browser.close(); }
});

test("a phone turns on alerts and the Mac can read its answer", { skip: !process.env.BROWSER }, async () => {
  const { chromium } = createRequire(import.meta.url)(process.env.PLAYWRIGHT), browser = await chromium.launch({ executablePath: process.env.BROWSER });
  try {
    const b64 = (data) => Buffer.from(data).toString("base64url"), derive = async (secret, info) => Buffer.from(await webcrypto.subtle.deriveBits({ name: "HKDF", hash: "SHA-256", salt: new Uint8Array(), info: Buffer.from(info) }, await webcrypto.subtle.importKey("raw", secret, "HKDF", false, ["deriveBits"]), 256));
    const pair = async () => b64(await webcrypto.subtle.exportKey("raw", (await webcrypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"])).publicKey));
    const secret = randomBytes(32), sender = await pair(), theirs = await pair(), id = (await derive(secret, "passrat-phone-id-v1")).subarray(0, 16).toString("hex");
    const code = b64(Buffer.concat([secret, Buffer.from(sender, "base64url")])), context = await browser.newContext({ permissions: ["notifications", "clipboard-read", "clipboard-write"] }), sent = [];
    // A browser without a push service can't really subscribe.
    await context.addInitScript(({ theirs }) => {
      const raw = (t) => Uint8Array.from(atob(t.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
      Notification.requestPermission = async () => "granted";
      PushManager.prototype.getSubscription = async () => null;
      PushManager.prototype.subscribe = async (options) => { window.asked = [...new Uint8Array(options.applicationServerKey)]; return { endpoint: "https://web.push.apple.com/made-up", getKey: (name) => (name === "auth" ? new Uint8Array(16).fill(5) : raw(theirs)).buffer }; };
    }, { theirs });
    const tab = await context.newPage(), errors = []; tab.setDefaultTimeout(5000);
    tab.on("request", (r) => sent.push(r.url())); tab.on("pageerror", (e) => errors.push(e.message)); tab.on("console", (m) => { if (m.type() === "error") errors.push(m.text()); });
    await tab.goto(new URL("/phone", url).href); await tab.waitForSelector("#paste:not([hidden])");
    await tab.fill("#typed", "wrong"); await tab.fill("#typed", " " + code); await tab.waitForSelector("#allow:not([hidden])");
    await tab.click("#turnon"); await tab.waitForFunction(() => document.getElementById("problem").textContent.includes("used already"));
    await put(`phone-${id}.json`, { expires: soon() });
    await tab.goto("about:blank"); await tab.goto(new URL("/phone#" + code, url).href); await tab.waitForSelector("#allow:not([hidden])");
    assert.ok(!tab.url().includes("#"));
    await tab.click("#turnon"); await tab.waitForSelector("#done:not([hidden])");
    const box = Buffer.from(await (await vault.get(`passrat/phone-${id}.bin`)).arrayBuffer()), number = await tab.textContent("#number");
    assert.match(number, /^\d{3} \d{3}$/); assert.deepEqual(await tab.evaluate(() => window.asked), [...Buffer.from(sender, "base64url")]);
    const aes = await webcrypto.subtle.importKey("raw", await derive(secret, "passrat-phone-pair-v1"), "AES-GCM", false, ["decrypt"]);
    const answer = JSON.parse(Buffer.from(await webcrypto.subtle.decrypt({ name: "AES-GCM", iv: box.subarray(0, 12), additionalData: Buffer.from("passrat-phone-v1 " + id) }, aes, box.subarray(12))));
    assert.equal(answer.endpoint, "https://web.push.apple.com/made-up"); assert.equal(Buffer.from(answer.publicKey, "base64").toString("base64url"), theirs);
    assert.ok(!sent.some((address) => address.includes(code) && !address.includes("#")), "the code is never sent"); assert.deepEqual(errors.filter((e) => !e.includes("404")), []);
    // On an iPhone, Safari only passes the code on to the page on the Home Screen.
    const iphone = await browser.newContext({ userAgent: "Mozilla/5.0 (iPhone; CPU iPhone OS 27_2 like Mac OS X)", permissions: ["clipboard-read", "clipboard-write"] }), safari = await iphone.newPage();
    await safari.goto(new URL("/phone#" + code, url).href); await safari.click("#copy"); assert.equal(await safari.evaluate(() => navigator.clipboard.readText()), code);
    if (process.env.PHONE_EXAMPLE) await writeFile(process.env.PHONE_EXAMPLE, JSON.stringify({ secret: secret.toString("base64"), sender: Buffer.from(sender, "base64url").toString("base64"), id, box: box.toString("base64"), number, code }, null, 1) + "\n");
  } finally { await browser.close(); }
});

test("a phone answers a question with its passkey", { skip: !process.env.BROWSER }, async () => {
  const { chromium } = createRequire(import.meta.url)(process.env.PLAYWRIGHT), browser = await chromium.launch({ executablePath: process.env.BROWSER });
  try {
    const host = "passrat.example.workers.dev", secret = randomBytes(32), errors = [];
    let key = secret;
    const derive = async (info) => Buffer.from(await webcrypto.subtle.deriveBits({ name: "HKDF", hash: "SHA-256", salt: new Uint8Array(), info: Buffer.from(info) }, await webcrypto.subtle.importKey("raw", key, "HKDF", false, ["deriveBits"]), 256));
    const aes = async (info, use) => webcrypto.subtle.importKey("raw", await derive(info), "AES-GCM", false, [use]), point = async () => Buffer.from(await webcrypto.subtle.exportKey("raw", (await webcrypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"])).publicKey));
    const open = async (box, info, about) => JSON.parse(Buffer.from(await webcrypto.subtle.decrypt({ name: "AES-GCM", iv: box.subarray(0, 12), additionalData: Buffer.from(about) }, await aes(info, "decrypt"), box.subarray(12))));
    const sender = await point(), theirs = await point(), id = (await derive("passrat-phone-id-v1")).subarray(0, 16).toString("hex"), saved = async (name) => Buffer.from(await (await vault.get("passrat/" + name)).arrayBuffer());
    const question = { id: randomUUID(), agent: "Claude", topic: "Made-up thread", text: "Is <b>this</b> a \"test\"? 🐀", options: ["Yes, it is", "No"] };
    const publish = async (questions) => { const iv = randomBytes(12); await put(`ask-${(await derive("passrat-phone-mail-v1")).subarray(0, 16).toString("hex")}.bin`, Buffer.concat([iv, Buffer.from(await webcrypto.subtle.encrypt({ name: "AES-GCM", iv, additionalData: Buffer.from("passrat-phone-ask-v1 " + id) }, await aes("passrat-phone-ask-v1", "encrypt"), Buffer.from(JSON.stringify({ questions }))))])); };
    const context = await browser.newContext({ viewport: { width: 390, height: 780 }, serviceWorkers: "block" }), tab = await context.newPage();
    // No push service here, so subscribing is made up.
    await context.addInitScript((theirs) => {
      const push = { endpoint: "https://web.push.apple.com/made-up", getKey: (name) => new Uint8Array(name === "auth" ? 16 : theirs).buffer };
      Notification.requestPermission = async () => "granted";
      Object.defineProperty(navigator.serviceWorker, "ready", { value: Promise.resolve({ pushManager: { getSubscription: async () => null, subscribe: async () => push } }) });
    }, [...theirs]);
    tab.setDefaultTimeout(8000); tab.on("pageerror", (error) => errors.push(error.message));
    // The page at its real kind of address, because the passkey signs that too.
    await context.route(`https://${host}/**`, async (route) => {
      const asked = route.request(), got = await ask(asked.method(), new URL(asked.url()).pathname, { body: asked.postDataBuffer() ?? undefined });
      await route.fulfill({ status: got.status, headers: Object.fromEntries(got.headers), body: Buffer.from(await got.arrayBuffer()) });
    });
    const tools = await context.newCDPSession(tab); await tools.send("WebAuthn.enable");
    const { authenticatorId } = await tools.send("WebAuthn.addVirtualAuthenticator", { options: { protocol: "ctap2", transport: "internal", hasResidentKey: true, hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true } });
    await put(`phone-${id}.json`, { expires: soon() });
    await tab.goto(`https://${host}/phone#${Buffer.concat([secret, sender]).toString("base64url")}`); await tab.waitForSelector("#allow:not([hidden])");
    await tab.click("#face"); await tab.waitForSelector("#face[disabled]"); await tab.click("#turnon"); await tab.waitForSelector("#done:not([hidden])");
    const number = await tab.textContent("#number"), pair = await saved(`phone-${id}.bin`), added = await open(pair, "passrat-phone-pair-v1", "passrat-phone-v1 " + id);
    assert.equal(Buffer.from(added.passkey.publicKey, "base64").length, 65); assert.ok(!(await tab.evaluate(() => localStorage.getItem("passkey"))).includes("publicKey"));
    key = Buffer.from(added.key, "base64"); const mail = (await derive("passrat-phone-mail-v1")).subarray(0, 16).toString("hex");
    await tab.reload(); await tab.waitForSelector("#done:not([hidden])"); assert.equal(await tab.textContent("#number"), number, "not allowed on the Mac yet");

    await publish([]); await tab.waitForSelector("#ask:not([hidden])"); assert.ok(await tab.isVisible("#empty"));
    await publish([question]); await tab.waitForSelector("article button:not([disabled])");
    assert.ok((await tab.textContent("article")).includes(question.text)); assert.ok(!(await tab.isVisible("#nokey")));
    if (process.env.PHONE_SHOT) await tab.screenshot({ path: process.env.PHONE_SHOT });

    await tools.send("WebAuthn.setUserVerified", { authenticatorId, isUserVerified: false });
    await tab.click("article button"); await tab.waitForFunction(() => document.getElementById("problem").textContent.startsWith("Not sent"));
    assert.ok(!(await has(`reply-${mail}-${question.id}.bin`)), "nothing is sent when Face ID fails");
    await tools.send("WebAuthn.setUserVerified", { authenticatorId, isUserVerified: true });
    await tab.click("article button"); await tab.waitForFunction(() => document.querySelector("article")?.textContent.includes("Sent."));
    const box = await saved(`reply-${mail}-${question.id}.bin`), reply = await open(box, "passrat-phone-answer-v1", `passrat-phone-answer-v1 ${id} ${question.id}`);
    assert.equal(reply.option, "Yes, it is"); assert.equal(JSON.parse(Buffer.from(reply.client, "base64")).origin, "https://" + host);
    await vault.delete(`passrat/ask-${mail}.bin`); await tab.waitForSelector("#empty:not([hidden])"); assert.ok(await tab.isVisible("#ask"), "still allowed when nothing is open");
    // Added without a passkey: it can read, not answer.
    await tab.evaluate(() => localStorage.removeItem("passkey")); await tab.reload(); await publish([question]); await tab.waitForSelector("article button"); assert.ok(await tab.isDisabled("article button")); assert.ok(await tab.isVisible("#nokey"));
    assert.deepEqual(errors, []);
    if (process.env.ANSWER_EXAMPLE) await writeFile(process.env.ANSWER_EXAMPLE, JSON.stringify({ secret: secret.toString("base64"), sender: sender.toString("base64"), host, number, pair: pair.toString("base64"), mailbox: mail, question, box: box.toString("base64") }, null, 2) + "\n");
  } finally { await browser.close(); }
});

test("questions and answers only pass for a phone the Mac left questions for", async () => {
  const id = randomBytes(16).toString("hex"), question = randomUUID(), send = (body, path = `${id}/${question}`) => ask("PUT", "/v1/ask/" + path, { body });
  assert.equal((await ask("GET", "/v1/ask/" + id)).status, 404); assert.equal((await send(randomBytes(300))).status, 404);
  await put(`ask-${id}.bin`, Buffer.from("made-up"));
  assert.equal(await (await ask("GET", "/v1/ask/" + id)).text(), "made-up");
  assert.equal((await send(randomBytes(9000))).status, 413); assert.equal((await send(randomBytes(10))).status, 413);
  for (const bad of [`${id}/../x`, `${id}/${"a".repeat(36)}`, `${id}/${question}/x`, `${id.slice(1)}/${question}`]) assert.equal((await send(randomBytes(300), bad)).status, 404, bad);
  assert.ok(!(await has(`reply-${id}-${question}.bin`))); assert.equal((await send(randomBytes(300))).status, 200); assert.ok(await has(`reply-${id}-${question}.bin`));
  for (let i = 0; i < 19; i++) await put(`reply-${id}-${randomUUID()}.bin`, "x"); assert.equal((await send(randomBytes(300), `${id}/${randomUUID()}`)).status, 429);
});

test("a phone's answer is taken once, and only for a fresh code", async () => {
  const id = randomBytes(16).toString("hex"), send = (body, to = id) => ask("PUT", "/v1/phone/" + to, { body });
  assert.equal((await send(randomBytes(300))).status, 404);
  await put(`phone-${id}.json`, { expires: 1 }); assert.equal((await send(randomBytes(300))).status, 404);
  await put(`phone-${id}.json`, { expires: soon() });
  assert.equal((await send(randomBytes(9000))).status, 413); assert.equal((await send(randomBytes(5))).status, 413);
  const all = Array.from({ length: 6 }, () => randomBytes(300)), answers = await Promise.all(all.map((box) => send(box)));
  assert.equal(answers.filter((a) => a.status === 200).length, 1);
  const won = all[answers.findIndex((a) => a.status === 200)];
  assert.equal((await send(won)).status, 200, "the same phone may send it again"); assert.equal((await send(randomBytes(300))).status, 404);
  assert.deepEqual(Buffer.from(await (await vault.get(`passrat/phone-${id}.bin`)).arrayBuffer()), won);
  for (const [path, type] of [["/phone", "text/html"], ["/phone/worker.js", "text/javascript"], ["/phone/manifest.json", "application/manifest+json"], ["/phone/icon.png", "image/png"]]) {
    const seen = await ask("GET", path); assert.equal(seen.status, 200); assert.ok(seen.headers.get("content-type").startsWith(type)); await seen.arrayBuffer();
  }
});

test("a serial works once, for one PC", async () => {
  const { access, id, owner } = await serial(), device = randomUUID();
  const all = await Promise.all(Array.from({ length: 8 }, (_, i) => redeem(access, i ? randomUUID() : device)));
  assert.equal(all.filter((a) => a.status === 200).length, 1);
  const { device: winner } = await (await vault.get(`passrat/used-${id}.json`)).json();
  const first = await (await redeem(access, winner)).json(), second = await (await redeem(access, winner)).json();
  assert.equal(first.owner, owner); assert.equal(first.proof, "cHJvb2Y=");
  assert.equal((await ask("GET", "/v1/files", { token: first.token })).status, 401, "a new token replaces the old one");
  assert.equal((await ask("GET", "/v1/files", { token: second.token })).status, 200);
});

test("bad, old and cancelled serials, and an owner's own id, are refused alike", async () => {
  const old = await serial({ expires: 1 }), good = await serial(), gone = await serial();
  await vault.delete(`passrat/serial-${gone.id}.json`);
  for (const [access, device] of [[randomBytes(32).toString("base64"), randomUUID()], [old.access, randomUUID()], [gone.access, randomUUID()], [good.access, good.owner], [good.access, "../x"], ["%", randomUUID()], [null, null]]) {
    const answer = await redeem(access, device);
    assert.equal(answer.status, 403); assert.deepEqual(await answer.json(), { error: "bad_serial" });
  }
  // A PC can't take the id of another person's PC either.
  const device = randomUUID(), other = await serial();
  assert.equal((await redeem(good.access, device)).status, 200);
  assert.equal((await redeem(other.access, device)).status, 403);
  assert.equal((await redeem(other.access, randomUUID())).status, 200, "and that attempt doesn't use up the serial");
});

test("a PC reads only its own files, until it is cut off", async () => {
  const { access, id, owner } = await serial(), device = randomUUID(), other = randomUUID(), mac = randomUUID();
  const { token } = await (await redeem(access, device)).json();
  for (const name of [`${owner}_${device}.passrat-sync`, `${mac}_${device}.passrat-sync`, `${owner}_${other}.passrat-sync`, `${device}_${owner}.passrat-sync`, `${owner}.passrat-mac`, `${mac}.passrat-mac`]) await put(name, name);
  const list = (await (await ask("GET", "/v1/files", { token })).json()).files;
  assert.deepEqual(list.map((f) => f.name).sort(), [`${owner}.passrat-mac`, `${owner}_${device}.passrat-sync`, `${mac}_${device}.passrat-sync`].sort());
  for (const name of [`${owner}_${other}.passrat-sync`, `${mac}.passrat-mac`, `serial-${id}.json`, `x_${device}.passrat-sync`, `..%2f${owner}.passrat-mac`]) assert.equal((await ask("GET", "/v1/files/" + name, { token })).status, 404, name);
  const saved = `${randomUUID()}.passrat-file`;
  await put(saved, "sealed");
  assert.equal(await (await ask("GET", "/v1/files/" + saved, { token })).text(), "sealed", "a saved file, for who knows its id");
  assert.ok(!(await (await ask("GET", "/v1/files", { token })).text()).includes("passrat-file"), "but it isn't listed");
  assert.equal((await ask("GET", "/v1/files/" + saved)).status, 401);
  const mine = await ask("GET", `/v1/files/${owner}_${device}.passrat-sync`, { token });
  assert.equal(await mine.text(), `${owner}_${device}.passrat-sync`);
  assert.equal(mine.headers.get("etag"), list.find((f) => f.name.startsWith(owner + "_")).tag);
  assert.equal((await ask("GET", `/v1/files/${owner}_${device}.passrat-sync`, { token, headers: { "If-None-Match": mine.headers.get("etag") } })).status, 304);

  assert.equal((await ask("PUT", "/v1/card", { token, body: JSON.stringify({ id: device, name: "PC" }) })).status, 200);
  assert.ok(await has(`${device}.passrat-pc`)); assert.ok(!(await has(`${device}.passrat-mac`)));
  assert.equal((await ask("PUT", "/v1/card", { token, body: JSON.stringify({ id: owner }) })).status, 400);
  assert.equal((await ask("PUT", "/v1/card", { token, body: JSON.stringify({ id: device, x: "x".repeat(70000) }) })).status, 413);
  assert.equal((await ask("PUT", "/v1/changes", { token, body: "sealed" })).status, 200);
  assert.equal(await (await vault.get(`passrat/${device}.passrat-changes`)).text(), "sealed", "under this device's own name");
  assert.equal((await ask("PUT", "/v1/changes", { token, body: "x".repeat(270000) })).status, 413);
  assert.equal((await ask("PUT", "/v1/changes", { body: "sealed" })).status, 401);
  assert.equal((await ask("GET", `/v1/files/${device}.passrat-changes`, { token })).status, 404);
  assert.ok(!(await (await ask("GET", "/v1/files", { token })).text()).includes("passrat-changes"));
  for (const bad of [undefined, "x", token.slice(0, -1) + (token.endsWith("0") ? "1" : "0")]) assert.equal((await ask("GET", "/v1/files", { token: bad })).status, 401);
  await vault.delete(`passrat/serial-${id}.json`);
  assert.equal((await ask("GET", "/v1/files", { token })).status, 401);
  assert.equal((await ask("PUT", "/v1/changes", { token, body: "sealed" })).status, 401);
  assert.equal((await redeem(access, device)).status, 403);
});

async function link(kind, name, content, more = {}) {
  const id = randomBytes(16).toString("hex"), key = randomBytes(32), nonce = randomBytes(12);
  const head = Buffer.from(JSON.stringify({ kind, name })), size = Buffer.alloc(4); size.writeUInt32BE(head.length);
  const aes = await webcrypto.subtle.importKey("raw", key, "AES-GCM", false, ["encrypt"]);
  const sealed = await webcrypto.subtle.encrypt({ name: "AES-GCM", iv: nonce, additionalData: Buffer.from("passrat-link-v1 " + id) }, aes, Buffer.concat([size, head, content]));
  await put(`link-${id}.json`, { expires: soon(), ...more }); await put(`link-${id}.bin`, Buffer.concat([nonce, Buffer.from(sealed)]));
  return { id, address: new URL(`/l/${id}#${key.toString("base64url")}`, url).href };
}

test("a link opens once, and looking at it doesn't count", async () => {
  const { id } = await link("text", "", Buffer.alloc(3_000_000, 7));
  for (let i = 0; i < 3; i++) { const seen = await ask("GET", "/l/" + id); assert.equal(seen.status, 200); assert.match(seen.headers.get("content-security-policy"), /default-src 'none'/); await seen.text(); }
  const all = await Promise.all(Array.from({ length: 10 }, () => ask("POST", "/v1/links/" + id)));
  const good = all.filter((a) => a.status === 200);
  assert.equal(good.length, 1); assert.ok((await good[0].arrayBuffer()).byteLength > 3_000_000);
  await new Promise((done) => setTimeout(done, 300));
  assert.ok(!(await has(`link-${id}.bin`)) && !(await has(`link-${id}.json`)) && (await has(`opened-${id}.json`)));
  const old = await link("text", "", Buffer.from("x"), { expires: 1 });
  assert.equal((await ask("POST", "/v1/links/" + old.id)).status, 404);
  assert.equal((await ask("GET", "/")).status, 404);
});

test("the nightly cleanup removes only what is over", async () => {
  const old = await link("text", "", Buffer.from("x"), { expires: 1 }), fresh = await link("text", "", Buffer.from("x")), late = await serial({ expires: 1 }), good = await serial(), used = await serial();
  const live = randomUUID(), cut = randomUUID();
  await put(`${live}.passrat-changes`, "x"); await put(`${cut}.passrat-changes`, "x");
  await redeem(used.access, live); await put(`serial-${used.id}.json`, { expires: 1, owner: used.owner });
  await put("phone-1.json", { expires: 1 }); await put("phone-1.bin", "x"); await put("phone-2.json", { expires: soon() });
  await put("ask-1.bin", "x"); await put("reply-1-2.bin", "x"); await put("opened-1.json", { at: 1 }); await put("a_b.passrat-sync", "x");
  await server.getWorker().scheduled({ cron: "17 3 * * *" });
  await new Promise((done) => setTimeout(done, 300));
  for (const [name, stays] of [[`link-${old.id}.json`, false], [`link-${old.id}.bin`, false], [`link-${fresh.id}.bin`, true], [`serial-${late.id}.json`, false], [`serial-${good.id}.json`, true], [`serial-${used.id}.json`, true], ["opened-1.json", false], ["phone-1.json", false], ["phone-1.bin", false], ["phone-2.json", true], ["ask-1.bin", true], ["reply-1-2.bin", true], ["a_b.passrat-sync", true], [`${live}.passrat-changes`, true], [`${cut}.passrat-changes`, false]])
    assert.equal(await has(name), stays, name);
});

test("too many requests from one address are slowed down", async () => {
  const all = [];
  for (let i = 0; i < 130; i++) all.push((await redeem("%", "x")).status);
  assert.deepEqual([...new Set(all)], [403, 429]);
  address = "192.0.2.250";
  assert.equal((await redeem("%", "x")).status, 403);
});
