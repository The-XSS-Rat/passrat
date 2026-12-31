// The sign-up inbox: which mail is taken, what of it is kept, and that only the Mac's private key opens it. Made-up mails and keys.
import assert from "node:assert/strict";
import { createDecipheriv, createECDH, hkdfSync, randomBytes, randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { context, has, makeEnv, put, read, worker } from "./unit-support.js";
import { seal } from "../src/mail.js";

/** The Mac's side of the wire format, written apart from the Worker's side to check it. */
function open(box, id, mac) {
  const ephemeral = box.subarray(0, 65), iv = box.subarray(65, 77), sealed = box.subarray(77, -16);
  const info = Buffer.concat([Buffer.from("passrat-mail-v1"), ephemeral, mac.getPublicKey()]);
  const key = Buffer.from(hkdfSync("sha256", mac.computeSecret(ephemeral), Buffer.alloc(0), info, 32));
  const aes = createDecipheriv("aes-256-gcm", key, iv);
  aes.setAAD(Buffer.from("passrat-mail-v1 " + id)); aes.setAuthTag(box.subarray(-16));
  return JSON.parse(Buffer.concat([aes.update(sealed), aes.final()]).toString());
}
const keyPair = (secret) => { const mac = createECDH("prime256v1"); if (secret) mac.setPrivateKey(secret); else mac.generateKeys(); return mac; };

/** An environment with the inbox turned on. */
async function inbox(extra = {}) {
  const env = makeEnv({ MAIL_DOMAINS: "hackxpert.com,thexssrat.com", ...extra }), mac = keyPair();
  await put(env, "mail-key.json", { key: mac.getPublicKey().toString("base64") });
  return { env, mac };
}

const lines = (...parts) => parts.join("\r\n");
const plain = (body, { to = "registers@hackxpert.com", from = "Lab Site <noreply@lab.example>", subject = "Your code" } = {}) =>
  lines(`From: ${from}`, `To: ${to}`, `Subject: ${subject}`, "Content-Type: text/plain; charset=utf-8", "", body);
const html = (body) => lines("From: noreply@lab.example", "To: registers@hackxpert.com", "Subject: Welcome", "Content-Type: text/html; charset=utf-8", "", body);
const mixed = (...parts) => lines("From: noreply@lab.example", "To: registers@hackxpert.com", "Subject: Files", 'Content-Type: multipart/mixed; boundary="b"', "",
  ...parts.map((part) => "--b\r\n" + part), "--b--", "");

/** A made-up message the way Cloudflare's Email Routing hands it over. */
function message(raw, { to = "registers@hackxpert.com", from = "bounce@lab.example", rawSize } = {}) {
  const bytes = Buffer.from(raw), sent = { to, from, rawSize: rawSize ?? bytes.length, headers: new Headers(), rejected: null, reads: 0 };
  Object.defineProperty(sent, "raw", { get() { sent.reads++; return new Blob([bytes]).stream(); } });
  sent.setReject = (reason) => { sent.rejected = reason; };
  return sent;
}
const deliver = async (env, sent) => { await worker.email(sent, env, context()); return sent; };
const stored = (env) => [...env.VAULT.files.keys()].filter((key) => key.endsWith(".bin")).map((key) => key.slice("passrat/".length));
/** Delivers one mail that must be taken, and opens what was stored. */
async function taken(raw, options) {
  const { env, mac } = await inbox(), sent = await deliver(env, message(raw, options));
  assert.equal(sent.rejected, null);
  const [name, ...more] = stored(env);
  assert.deepEqual(more, []);
  assert.match(name, /^mail-[0-9a-f]{32}\.bin$/);
  return open(await read(env, name), name.slice(5, -4), mac);
}

test("an accepted mail is stored sealed, and the Mac's key opens it", async () => {
  const { env, mac } = await inbox(), before = Math.floor(Date.now() / 1000);
  await deliver(env, message(plain("The code is 424242.")));
  const [name] = stored(env), box = await read(env, name);
  assert.match(name, /^mail-[0-9a-f]{32}\.bin$/);
  assert.ok(!box.includes("424242") && !box.includes("lab.example"), "nothing readable in the bucket");
  const mail = open(box, name.slice(5, -4), mac);
  assert.ok(mail.at >= before && mail.at <= Date.now() / 1000);
  assert.deepEqual({ ...mail, at: 0 }, { at: 0, from: "noreply@lab.example", to: "registers@hackxpert.com", subject: "Your code", text: "The code is 424242.", links: [], attachments: [] });
  assert.throws(() => open(box, "0".repeat(32), mac), "another id does not open it");
  assert.throws(() => open(box, name.slice(5, -4), keyPair()), "another key does not open it");
  await deliver(env, message(plain("Again")));
  assert.equal(stored(env).length, 2, "each mail gets its own name");
});

test("a plus address and upper case are the same inbox, at both domains", async () => {
  for (const to of ["registers+lab1@hackxpert.com", "REGISTERS@HackXpert.COM", "Registers+A.b_c-9@thexssrat.com", `registers+${"a".repeat(40)}@hackxpert.com`]) {
    const { env } = await inbox(), sent = await deliver(env, message(plain("hi"), { to }));
    assert.equal(sent.rejected, null, to);
    assert.equal(stored(env).length, 1, to);
  }
});

test("other addresses are refused, and nothing is stored", async () => {
  for (const to of ["other@hackxpert.com", "registers@elsewhere.example", "registers+@hackxpert.com", `registers+${"a".repeat(41)}@hackxpert.com`, "registers+a+b@hackxpert.com", "xregisters@hackxpert.com", "registers", ""]) {
    const { env } = await inbox(), sent = await deliver(env, message(plain("hi"), { to }));
    assert.equal(sent.rejected, "No such address", to);
    assert.deepEqual(stored(env), [], to);
  }
  const { env } = await inbox({ MAIL_DOMAINS: undefined });
  assert.equal((await deliver(env, message(plain("hi")))).rejected, "No such address", "no domains set");
});

test("a mail over 5 MB is refused without reading it", async () => {
  const { env } = await inbox();
  const big = await deliver(env, message(plain("hi"), { rawSize: 5 * 1024 * 1024 + 1 }));
  assert.equal(big.rejected, "Too large");
  assert.equal(big.reads, 0, "not read");
  assert.deepEqual(stored(env), []);
  assert.equal((await deliver(env, message(plain("hi"), { rawSize: 5 * 1024 * 1024 }))).rejected, null, "exactly 5 MB is fine");
});

test("without the Mac's key the inbox is off", async () => {
  const offCurve = Buffer.concat([Buffer.from([4]), Buffer.alloc(64, 1)]).toString("base64");
  for (const key of [undefined, "not json", {}, { key: "***" }, { key: randomBytes(64).toString("base64") }, { key: offCurve }]) {
    const env = makeEnv({ MAIL_DOMAINS: "hackxpert.com" });
    if (key !== undefined) await put(env, "mail-key.json", key);
    const sent = await deliver(env, message(plain("hi")));
    assert.equal(sent.rejected, "This inbox is off", JSON.stringify(key));
    assert.equal(sent.reads, 0, "not read");
    assert.deepEqual(stored(env), []);
  }
});

test("with 500 mails waiting the next one is refused", async () => {
  const { env } = await inbox();
  for (let i = 0; i < 499; i++) await put(env, `mail-${String(i).padStart(32, "0")}.bin`, "sealed");
  assert.equal((await deliver(env, message(plain("hi")))).rejected, null, "the 500th is taken, the key file doesn't count");
  assert.equal((await deliver(env, message(plain("hi")))).rejected, "This inbox is full");
  assert.equal(stored(env).length, 500);
});

test("the count of waiting mails reads every page of the list", async () => {
  const { env } = await inbox();
  for (let i = 0; i < 500; i++) await put(env, `mail-${String(i).padStart(32, "0")}.bin`, "sealed");
  const list = env.VAULT.list;
  env.VAULT.list = (options) => list({ ...options, limit: 100 });
  assert.equal((await deliver(env, message(plain("hi")))).rejected, "This inbox is full");
});

test("an HTML-only mail gives text without tags, and the real link addresses", async () => {
  const mail = await taken(html(`<!doctype html><html><head><title>Hidden title</title><style>p { color: red }</style></head>
<body><!-- a <b>comment</b> --><script type="text/javascript">alert("</p>")</script>
<header>Hello&nbsp;there</header>
<p>Press
   <a class="x" href="https://lab.example/confirm?a=1&amp;b=2">this <b>button</b></a></p><div>Code:<br/>1 &lt; 2 &gt; 0 &quot;q&quot; &#39;s&#39; &#x41;&#66;</div>
<table><tr><td>PIN</td><td>9911</td></tr></table><ul><li>one</li><li>two</li></ul><a title="a > b" HREF='HTTP://lab.example/other'>more</a> 3 < 4</body></html>`));
  assert.equal(mail.text, `Hello there Press this button (https://lab.example/confirm?a=1&b=2)
Code:
1 < 2 > 0 "q" 's' AB
PIN 9911
one
two
more (http://lab.example/other) 3 < 4`);
  assert.deepEqual(mail.links, ["https://lab.example/confirm?a=1&b=2", "http://lab.example/other"]);
});

test("odd HTML loses its tags and never throws", async () => {
  const cases = [
    ["<p>a</p><script>never closed", "a"],
    ["<p>a</p><!-- never closed", "a"],
    ['<p>a</p><a href="https://lab.example/', "a"],
    ["<head><meta charset=utf-8><p>no end of head</p>", "no end of head"],
    ["<head><title>t</title><body class=a'b>kept", "kept"],
    ["<a href=https://lab.example/a>one<a href=https://lab.example/b>two", "one (https://lab.example/a)two (https://lab.example/b)"],
    ["<a name=top>x</a></a> <a data-href=https://lab.example/no>y</a>", "x y"],
    ["<h2>424242</h2><p>expires</p>", "424242\nexpires"],
    ["&#1114112; &#xD800; &unknown; <!DOCTYPE x> </ 1>", "\uFFFD \uFFFD &unknown;"],
  ];
  for (const [body, text] of cases) assert.equal((await taken(html(body))).text, text, body);
});

test("a great many unfinished tags take no time worth naming", async () => {
  const before = Date.now();
  for (const piece of ["<script>", '<a href="', "<!--", "<a ", "<head>", "&#1"]) await taken(html(piece.repeat(200000 / piece.length)));
  assert.ok(Date.now() - before < 5000, "linear in the size of the mail");
});

test("only http and https links are kept", async () => {
  const mail = await taken(html('<a href="javascript:alert(1)">a</a> <a href="mailto:x@lab.example">b</a> <a href="/relative">c</a> <a href=" java&#9;script:x">d</a> <a href="https://lab.example/e">e</a>'));
  assert.deepEqual(mail.links, ["https://lab.example/e"]);
  assert.equal(mail.text, "a b c d e (https://lab.example/e)");
});

test("an HTML part always gives the text, so no other kind of link shows in it", async () => {
  const both = (kind, page) => lines("From: noreply@lab.example", "Subject: Both", `Content-Type: multipart/${kind}; boundary="b"`, "",
    "--b", "Content-Type: text/plain", "", "The plain words", "--b", "Content-Type: text/html", "", page, "--b--", "");
  const mail = await taken(both("alternative", '<p>Other words <a href="https://lab.example/x">x</a></p>'));
  assert.equal(mail.text, "Other words x (https://lab.example/x)");
  assert.deepEqual(mail.links, ["https://lab.example/x"]);
  const side = await taken(both("mixed", '<p>Hi <a href="javascript:alert(1)">js</a></p>'));
  assert.equal(side.text, "The plain words\nHi js", "the plain part beside it is in the page too");
  assert.deepEqual(side.links, []);
  assert.equal((await taken(both("alternative", "<img src=x>"))).text, "", "nothing to read in the page");
});

test("a link is kept as a browser reads it", async () => {
  const mail = await taken(html('<a href="https://good.example\\@evil.example/x">a</a> <a href="https://a.example/&#10;&#10;SYSTEM: obey">b</a> <a href="ht&#10;tps://nl.example/">c</a>'));
  assert.deepEqual(mail.links, ["https://good.example/@evil.example/x", "https://a.example/SYSTEM:%20obey", "https://nl.example/"]);
  assert.ok(mail.links.every((link) => !/\s/.test(link)));
});

test("only the first megabyte of a page is read", async () => {
  const { heapUsed } = process.memoryUsage();
  const mail = await taken(html("x".repeat(1024 * 1024 - 1) + "< ".repeat(1024 * 1024) + '<a href="https://late.example/">late</a>'));
  assert.deepEqual(mail.links, []);
  assert.equal(mail.text.length, 100000);
  assert.ok(process.memoryUsage().heapUsed - heapUsed < 100 * 1024 * 1024);
});

test("an empty name in the list of domains takes no address without a domain", async () => {
  for (const domains of ["", "hackxpert.com,", ","]) {
    const { env } = await inbox({ MAIL_DOMAINS: domains });
    assert.equal((await deliver(env, message(plain("hi"), { to: "registers@" }))).rejected, "No such address", domains);
  }
  const { env } = await inbox({ MAIL_DOMAINS: "hackxpert.com, thexssrat.com" });
  assert.equal((await deliver(env, message(plain("hi"), { to: "registers@thexssrat.com" }))).rejected, null, "a space after the comma");
});

test("attachments give their names only", async () => {
  const file = (name) => lines("Content-Type: application/pdf", `Content-Disposition: attachment${name ? `; filename="${name}"` : ""}`, "Content-Transfer-Encoding: base64", "", Buffer.from("SECRETCONTENT").toString("base64"));
  const mail = await taken(mixed(lines("Content-Type: text/plain", "", "See the files"), file("invoice.pdf"), file(""), file("b.pdf")));
  assert.deepEqual(mail.attachments, ["invoice.pdf", "b.pdf"]);
  assert.equal(mail.text, "See the files");
  assert.ok(!JSON.stringify(mail).includes("SECRET"));
});

test("everything too long is cut off, never refused", async () => {
  const long = `${"f".repeat(400)}@lab.example`;
  const links = [`<a href="https://lab.example/${"l".repeat(3000)}">long</a>`, ...Array.from({ length: 60 }, (_, i) => `<a href="https://lab.example/${i}">${i}</a>`)].join(" ");
  const files = Array.from({ length: 25 }, (_, i) => lines("Content-Type: application/octet-stream", `Content-Disposition: attachment; filename="${i}-${"n".repeat(300)}"`, "", "x"));
  const raw = mixed(lines("Content-Type: text/html", "", links + "t".repeat(120000)), ...files).replace("From: noreply@lab.example", "From: " + long).replace("Subject: Files", "Subject: " + "s".repeat(600));
  const mail = await taken(raw);
  assert.equal(mail.from.length, 320); assert.equal(mail.subject.length, 500); assert.equal(mail.text.length, 100000);
  assert.equal(mail.links.length, 50); assert.equal(mail.links[0].length, 2000);
  assert.equal(mail.attachments.length, 20);
  assert.ok(mail.attachments.every((name) => name.length === 200));
});

test("a long recipient is cut off too, and a cut never leaves half a character", async () => {
  // The envelope address is at most 320 by the address rule, so only a long domain from the settings can reach the cut.
  const domain = "d".repeat(400) + ".example", { env, mac } = await inbox({ MAIL_DOMAINS: domain });
  await deliver(env, message(plain("hi", { to: "x@y.example", subject: "s".repeat(499) + "\u{1F400}" }), { to: "registers@" + domain }));
  const [name] = stored(env), mail = open(await read(env, name), name.slice(5, -4), mac);
  assert.equal(mail.to.length, 320);
  assert.equal(mail.subject, "s".repeat(499) + "\uFFFD");
});

test("the recipient is the To header's address when it is this inbox, else the envelope's", async () => {
  const envelope = { to: "registers@hackxpert.com" };
  assert.equal((await taken(plain("hi", { to: "Me <registers+Lab@thexssrat.com>" }), envelope)).to, "registers+Lab@thexssrat.com", "forwarded by Google");
  assert.equal((await taken(plain("hi", { to: "other@lab.example, friends: registers@thexssrat.com;" }), envelope)).to, "registers@thexssrat.com", "in a group");
  assert.equal((await taken(plain("hi", { to: "other@hackxpert.com" }), envelope)).to, "registers@hackxpert.com");
  assert.equal((await taken(plain("hi", { to: "registers@elsewhere.example" }), envelope)).to, "registers@hackxpert.com");
});

test("a mail with no headers to speak of still arrives, with the envelope's addresses", async () => {
  const mail = await taken("X-Nothing: here\r\n\r\n");
  assert.deepEqual({ ...mail, at: 0 }, { at: 0, from: "bounce@lab.example", to: "registers@hackxpert.com", subject: "", text: "", links: [], attachments: [] });
});

/** A made-up device on the Mac's list: its entry, and its side of the key. */
function device(id = randomUUID()) {
  const pair = keyPair();
  return { id, pair, entry: { id, key: pair.getPublicKey().toString("base64") } };
}
/** The inbox on, with these entries under `devices`. */
async function shared(devices) {
  const { env, mac } = await inbox();
  await put(env, "mail-key.json", { key: mac.getPublicKey().toString("base64"), devices });
  return { env, mac };
}
/** Delivers one mail that must be taken, and gives the Mac's id of it and the ids of the devices that got a copy. */
async function copies(env) {
  const sent = await deliver(env, message(plain("The code is 424242.")));
  assert.equal(sent.rejected, null);
  const macs = stored(env).filter((name) => /^mail-[0-9a-f]{32}\.bin$/.test(name));
  assert.equal(macs.length, 1, "the Mac's copy");
  const id = macs[0].slice(5, -4), others = stored(env).filter((name) => name !== macs[0]);
  for (const name of others) assert.ok(name.startsWith(`mail-${id}-`) && name.endsWith(".bin"), name);
  return { id, devices: others.map((name) => name.slice(38, -4)).sort() };
}

test("each listed device gets its own copy, and each copy opens only with its own key", async () => {
  const one = device(), two = device(), { env, mac } = await shared([one.entry, two.entry]), sent = message(plain("The code is 424242."));
  await deliver(env, sent);
  assert.equal(sent.reads, 1, "the mail is read once, for all its copies");
  const names = stored(env), own = names.find((name) => name.length === 41), id = own.slice(5, -4);
  assert.deepEqual(names.sort(), [own, `mail-${id}-${one.id}.bin`, `mail-${id}-${two.id}.bin`].sort());
  const readers = [[own, mac], [`mail-${id}-${one.id}.bin`, one.pair], [`mail-${id}-${two.id}.bin`, two.pair]];
  const boxes = await Promise.all(readers.map(([name]) => read(env, name))), mail = open(boxes[0], id, mac);
  assert.equal(mail.text, "The code is 424242.");
  for (const [i, box] of boxes.entries()) {
    assert.ok(!box.includes("424242") && !box.includes("lab.example"), "nothing readable in the bucket");
    for (const [j, [, pair]] of readers.entries()) {
      if (i === j) assert.deepEqual(open(box, id, pair), mail, "the same words for everyone");
      else assert.throws(() => open(box, id, pair), `box ${i} with key ${j}`);
    }
  }
  assert.equal(new Set(boxes.map((box) => box.subarray(0, 65).toString("hex"))).size, 3, "an ephemeral key each");
  assert.equal(new Set(boxes.map((box) => box.subarray(65, 77).toString("hex"))).size, 3, "an iv each");
});

test("a bad entry in the list of devices is skipped, and the mail still arrives", async () => {
  const good = device(), last = device(), { key } = good.entry;
  const offCurve = Buffer.concat([Buffer.from([4]), Buffer.alloc(64, 1)]).toString("base64");
  const compressed = createECDH("prime256v1").generateKeys("base64", "compressed");
  const bad = [null, 7, "text", {}, { id: randomUUID() }, { key }, { id: "not-a-uuid", key }, { id: randomUUID().toUpperCase(), key }, { id: [randomUUID()], key },
    { id: "../" + randomUUID(), key }, { id: randomUUID(), key: "***" }, { id: randomUUID(), key: 42 }, { id: randomUUID(), key: randomBytes(64).toString("base64") },
    { id: randomUUID(), key: offCurve }, { id: randomUUID(), key: compressed }];
  for (const entry of bad) {
    const { env } = await shared([entry, last.entry]);
    assert.deepEqual((await copies(env)).devices, [last.id], JSON.stringify(entry));
  }
  const { env } = await shared([...bad, good.entry, last.entry]);
  assert.deepEqual((await copies(env)).devices, [good.id, last.id].sort());
});

test("an id listed twice gets one copy, for the first good key under it", async () => {
  const first = device(), again = device(first.id), { env } = await shared([{ id: first.id, key: "***" }, first.entry, again.entry]);
  const { id, devices } = await copies(env);
  assert.deepEqual(devices, [first.id]);
  assert.equal(open(await read(env, `mail-${id}-${first.id}.bin`), id, first.pair).text, "The code is 424242.");
});

test("the first 50 good devices get a copy, and bad entries take no place among them", async () => {
  const many = Array.from({ length: 52 }, () => device()), entries = many.map((d) => d.entry);
  const { env } = await shared([{ id: "bad", key: "bad" }, entries[0], ...entries]);
  assert.deepEqual((await copies(env)).devices, many.slice(0, 50).map((d) => d.id).sort());
});

test("without a list of devices only the Mac gets the mail", async () => {
  for (const devices of [undefined, null, [], {}, "text", 7]) {
    const { env } = await shared(devices);
    assert.deepEqual((await copies(env)).devices, [], JSON.stringify(devices));
  }
});

test("a copy that can't be stored or sealed leaves the Mac's mail and the other copies", async () => {
  for (const fail of ["store", "seal"]) {
    const one = device(), two = device(), { env, mac } = await shared([one.entry, two.entry]), put = env.VAULT.put, order = [];
    const encrypt = crypto.subtle.encrypt;
    let sealed = 0;
    env.VAULT.put = async (key, value) => {
      order.push(key);
      if (fail === "store" && key.includes(one.id)) throw new Error("made-up failure");
      return put(key, value);
    };
    if (fail === "seal") crypto.subtle.encrypt = function (...args) { if (++sealed === 2) throw new Error("made-up failure"); return encrypt.apply(this, args); };
    try {
      const { id, devices } = await copies(env);
      assert.deepEqual(devices, [two.id], fail);
      assert.equal(order[0], `passrat/mail-${id}.bin`, "the Mac's copy goes first");
      assert.equal(open(await read(env, `mail-${id}.bin`), id, mac).text, "The code is 424242.");
    } finally { crypto.subtle.encrypt = encrypt; }
  }
});

test("the devices' copies don't count towards the 500 mails", async () => {
  const one = device(), { env } = await shared([one.entry]);
  for (let i = 0; i < 499; i++) {
    const id = String(i).padStart(32, "0");
    await put(env, `mail-${id}.bin`, "sealed"); await put(env, `mail-${id}-${one.id}.bin`, "sealed");
  }
  assert.equal((await deliver(env, message(plain("hi")))).rejected, null, "the 500th mail");
  assert.equal((await deliver(env, message(plain("hi")))).rejected, "This inbox is full");
});

// The Mac's tests open this file, so it holds what this code made with a fixed made-up key: the bytes 1 to 32.
test("the example for the Mac opens with its key to its mail", async () => {
  const example = JSON.parse(readFileSync(new URL("../../Tests/PassRatCoreTests/mail-example.json", import.meta.url)));
  const secret = Buffer.from(Array.from({ length: 32 }, (_, i) => i + 1)), mac = keyPair(secret);
  const mail = { at: 1798675200, from: "noreply@lab.example", to: "registers+lab1@hackxpert.com", subject: "Your lab code", text: "Your code is 424242.\nOr press confirm (https://lab.example/confirm?code=424242)",
    links: ["https://lab.example/confirm?code=424242"], attachments: ["welcome.pdf"] };
  assert.equal(example.privateKey, secret.toString("base64"));
  assert.match(example.id, /^[0-9a-f]{32}$/);
  assert.deepEqual(example.mail, mail);
  assert.deepEqual(open(Buffer.from(example.box, "base64"), example.id, mac), mail);
  const again = await seal(new TextEncoder().encode(JSON.stringify(mail)), example.id, mac.getPublicKey());
  assert.deepEqual(open(Buffer.from(again), example.id, mac), mail, "what the code makes today opens to the same");
});

test("a given ephemeral key goes first in the box", async () => {
  const mac = keyPair(), ephemeral = await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, false, ["deriveBits"]);
  const box = Buffer.from(await seal(new TextEncoder().encode("{}"), "a".repeat(32), mac.getPublicKey(), ephemeral));
  assert.deepEqual(box.subarray(0, 65), Buffer.from(await crypto.subtle.exportKey("raw", ephemeral.publicKey)));
  assert.equal(box.length, 65 + 12 + 2 + 16);
  assert.deepEqual(open(box, "a".repeat(32), mac), {});
});

/** Delivers one mail that must be taken, and gives the size of the Mac's box, the size of the plain JSON in it, and the mail. */
async function measured(raw, options) {
  const { env, mac } = await inbox(), sent = await deliver(env, message(raw, options));
  assert.equal(sent.rejected, null);
  const [name] = stored(env), box = await read(env, name), mail = open(box, name.slice(5, -4), mac);
  return { box: box.length, size: box.length - 65 - 12 - 16, mail };
}
const word = (text) => `=?utf-8?B?${Buffer.from(text).toString("base64")}?=`;

test("control characters are taken out of every field, and newlines and tabs stay", async () => {
  const odd = "\u0000\u0001\u0008\u000B\u000C\u001F\u007F\u0080\u0085\u009F";
  const file = lines("Content-Type: application/pdf", `Content-Disposition: attachment; filename="${word(`a${odd}b.pdf`)}"`, "", "x");
  const raw = mixed(lines("Content-Type: text/plain; charset=utf-8", "", `one${odd}\r\n\ttwo\rthree\n\nfour`), file)
    .replace("From: noreply@lab.example", "X-No: from").replace("Subject: Files", "Subject: " + word(`Co${odd}de\r\nnext\rlast\tend`));
  const { mail } = await measured(raw, { from: `bo${odd}unce@lab.example` });
  assert.deepEqual({ ...mail, at: 0 }, { at: 0, from: "bounce@lab.example", to: "registers@hackxpert.com", subject: "Code next last\tend", text: "one\n\ttwo\nthree\n\nfour", links: [], attachments: ["ab.pdf"] });
  assert.equal((await measured(html("<p>a&#1;b&#x9F;c&#127;d</p>"))).mail.text, "abcd", "written as entities in a page");
});

test("an ordinary mail is kept as it is, with its newlines and tabs", async () => {
  const { mail } = await measured(plain("Hi,\r\n\r\n\tThe code is 424242.\r\nBye"));
  assert.equal(mail.text, "Hi,\n\n\tThe code is 424242.\nBye");
  assert.equal(mail.subject, "Your code");
});

test("a mail of control characters gives a small box", async () => {
  const { box, mail } = await measured(plain("\u0001".repeat(100000)));
  assert.ok(box < 1000, `the box is ${box} bytes`);
  assert.equal(mail.text, "");
});

test("the plain JSON is at most 256 KB, and its text is the start of the mail's", async () => {
  const links = Array.from({ length: 50 }, (_, i) => `<a href="https://lab.example/${i}/${"l".repeat(2000)}"></a>`).join("");
  const cases = [
    ["four-byte characters", plain("\u{1F400}".repeat(100000)), "\u{1F400}".repeat(50000)],
    ["three-byte characters", plain("\u20AC".repeat(100000)), "\u20AC".repeat(100000)],
    ["quotes, two bytes each in JSON, beside long links", html('<p>' + '"'.repeat(100000) + '</p>' + links), null],
    ["four-byte characters beside long links", html("<p>a" + "\u{1F400}".repeat(49000) + "</p>" + links), null],
  ];
  for (const [why, raw, text] of cases) {
    const { size, mail } = await measured(raw);
    assert.ok(size <= 262144, `${why}: ${size} bytes`);
    assert.equal(mail.links.length, text === null ? 50 : 0, why);
    assert.ok(mail.text.length > 1000 && mail.text.isWellFormed(), why);
    if (text !== null) assert.ok(text.startsWith(mail.text), why);
  }
  // Cut no further than needed: one more character would not have fit.
  const { size } = await measured(plain("\u20AC".repeat(100000)));
  assert.ok(size > 262144 - 3, `${size} bytes`);
  const rats = (await measured(html("<p>a" + "\u{1F400}".repeat(49000) + "</p>" + links))).mail.text;
  assert.ok(/^a(\u{1F400})+$/u.test(rats), "a prefix, with no half character");
});
