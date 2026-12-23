// The owner's page: which PCs, serial keys and links there are, what happened, and buttons to end them.
// It is behind Cloudflare Access and also checks that login itself. It shows no names, because those are encrypted
// and it has no key. PassRat on the Mac shows the same short codes next to the names.
const FOLDER = "passrat/", ID = { serial: /^[0-9a-f]{64}$/, link: /^[0-9a-f]{32}$/ };
const now = () => Math.floor(Date.now() / 1000);
const escape = (text) => String(text).replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
const bytes = (text) => Uint8Array.from(atob(text.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
const parse = (text) => JSON.parse(new TextDecoder().decode(bytes(text)));

/** True only for a login that Access signed for this page. */
async function signedIn(request, env) {
  try {
    if (!/^[a-z0-9-]+$/.test(env.ACCESS_TEAM ?? "") || !env.ACCESS_AUD) return false;
    const issuer = `https://${env.ACCESS_TEAM}.cloudflareaccess.com`;
    const [head, body, signature, more] = (request.headers.get("Cf-Access-Jwt-Assertion") ?? "").split(".");
    if (!signature || more !== undefined) return false;
    const { kid, alg } = parse(head), claims = parse(body);
    if (alg !== "RS256" || !kid || claims.iss !== issuer || ![claims.aud].flat().includes(env.ACCESS_AUD) || !(claims.exp > now()) || claims.nbf > now() + 60) return false;
    const { keys } = await (await fetch(`${issuer}/cdn-cgi/access/certs`)).json(), jwk = keys.find((key) => key.kid === kid);
    if (!jwk) return false;
    const algorithm = { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" };
    const key = await crypto.subtle.importKey("jwk", { kty: "RSA", n: jwk.n, e: jwk.e }, algorithm, false, ["verify"]);
    return await crypto.subtle.verify(algorithm, key, bytes(signature), new TextEncoder().encode(`${head}.${body}`));
  } catch { return false; }
}

async function everything(env) {
  const names = new Map();
  let cursor;
  do {
    const found = await env.VAULT.list({ prefix: FOLDER, cursor });
    for (const file of found.objects) names.set(file.key.slice(FOLDER.length), file.size);
    cursor = found.truncated ? found.cursor : undefined;
  } while (cursor);
  const data = {};
  for (const name of names.keys()) {
    if (!/^(serial|used|link|opened)-[0-9a-f]+\.json$/.test(name)) continue;
    try { data[name] = await (await env.VAULT.get(FOLDER + name)).json(); } catch { data[name] = {}; }
  }
  return { names, data };
}

const when = (seconds) => (seconds > 0 ? new Date(seconds * 1000).toISOString().slice(0, 16).replace("T", " ") + " UTC" : "unknown");
const code = (id) => escape(String(id).slice(0, 6).toUpperCase());
const size = (count) => (count < 1e6 ? `${Math.ceil(count / 1e3)} kB` : `${(count / 1e6).toFixed(1)} MB`);
const button = (kind, id, text) => `<form method="post" action="/end"><input type="hidden" name="kind" value="${kind}"><input type="hidden" name="id" value="${escape(id)}"><button>${text}</button></form>`;
const table = (heads, rows, none) => (rows.length ? `<table><tr>${heads.map((h) => `<th>${h}</th>`).join("")}</tr>${rows.map((r) => `<tr>${r.map((c) => `<td>${c}</td>`).join("")}</tr>`).join("")}</table>` : `<p>${none}</p>`);

function page({ names, data }, headers) {
  const ids = (kind) => Object.keys(data).filter((name) => name.startsWith(kind + "-")).map((name) => name.slice(kind.length + 1, -5));
  const serials = [...new Set([...ids("serial"), ...ids("used")])].map((id) => ({ id, serial: data[`serial-${id}.json`], used: data[`used-${id}.json`] }));
  const pcs = serials.filter((s) => s.used).sort((a, b) => b.used.at - a.used.at);
  const open = serials.filter((s) => !s.used), links = ids("link"), events = [];
  for (const { id, used } of pcs) events.push([used.at, `Serial key ${code(id)} was used by PC ${code(used.device)}`], [used.seen, `PC ${code(used.device)} connected`]);
  for (const id of ids("opened")) events.push([data[`opened-${id}.json`].at, `Link ${code(id)} was opened`]);
  const total = { "Vault": 0, "Saved files": 0, "One-time links": 0, "Everything else": 0 };
  for (const [name, count] of names) total[name.endsWith(".passrat-sync") ? "Vault" : name.endsWith(".passrat-file") ? "Saved files" : name.startsWith("link-") ? "One-time links" : "Everything else"] += count;
  const nonce = crypto.randomUUID();
  const html = `<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>PassRat admin</title>
<style nonce="${nonce}">:root{color-scheme:light dark}body{font:16px/1.5 system-ui;max-width:52rem;margin:2rem auto;padding:0 1rem}table{border-collapse:collapse;width:100%}th,td{text-align:left;padding:.45rem .6rem;border-bottom:1px solid #8885}form{margin:0}button{font:inherit;padding:.25rem .7rem}</style>
<h1>PassRat admin</h1><p>This page can end access, but can't read your vault. Names are encrypted, so look up the codes in PassRat on your Mac, under People and Links.</p>
<h2>PCs</h2>${table(["PC", "Serial key", "Since", "Last seen", ""], pcs.map(({ id, serial, used }) => [code(used.device), code(id), when(used.at), when(used.seen), serial ? button("serial", id, "Cut off") : "Cut off"]), "No PC uses a serial key.")}
<p>Cutting a PC off here stops it right away. Also remove it in PassRat, which then marks the keys to replace.</p>
<h2>Unused serial keys</h2>${table(["Serial key", "Works until", ""], open.map(({ id, serial }) => [code(id), when(serial.expires), button("serial", id, "Cancel")]), "None.")}
<h2>One-time links</h2>${table(["Link", "Works until", "Size", ""], links.map((id) => [code(id), when(data[`link-${id}.json`].expires), size(names.get(`link-${id}.bin`) ?? 0), button("link", id, "Cancel")]), "No link is waiting to be opened.")}
<h2>Storage</h2>${table(["", "Size"], [...Object.entries(total), ["Total", [...names.values()].reduce((a, b) => a + b, 0)]].map(([name, count]) => [name, size(count)]), "")}
<h2>Recent activity</h2>${table(["When", "What"], events.sort((a, b) => b[0] - a[0]).slice(0, 50).map(([at, what]) => [when(at), what]), "Nothing yet.")}</html>`;
  return new Response(html, { headers: { ...headers, "Content-Type": "text/html; charset=utf-8", "Content-Security-Policy": `default-src 'none'; style-src 'nonce-${nonce}'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'` } });
}

export default {
  async fetch(request, env) {
    // Not no-referrer: with that, browsers hide the origin of the forms below, which is checked.
    const headers = { "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff", "Referrer-Policy": "same-origin", "X-Robots-Tag": "noindex" };
    if (!(await signedIn(request, env))) return new Response("Sign in through Cloudflare Access first.", { status: 403, headers });
    const { pathname, origin } = new URL(request.url), route = `${request.method} ${pathname}`;
    try {
      if (route === "GET /") return page(await everything(env), headers);
      if (route === "POST /end") {
        if (request.headers.get("Origin") !== origin) return new Response("Refused.", { status: 403, headers });
        const form = await request.formData(), kind = form.get("kind"), id = form.get("id");
        if (!Object.hasOwn(ID, kind) || !ID[kind].test(id)) return new Response("Refused.", { status: 400, headers });
        await env.VAULT.delete(kind === "serial" ? `${FOLDER}serial-${id}.json` : [`${FOLDER}link-${id}.json`, `${FOLDER}link-${id}.bin`]);
        return new Response(null, { status: 303, headers: { ...headers, Location: "/" } });
      }
      return new Response("Not found.", { status: 404, headers });
    } catch { return new Response("That didn't work. Try again.", { status: 500, headers }); }
  },
};
