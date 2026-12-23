// The page behind a one-time link. The key is after the # in the address, which a browser never sends.
// Content: AES-256-GCM, 12-byte nonce in front and the tag at the end, with "passrat-link-v1 <id>" bound in. Inside:
// 4 bytes with the length of a JSON header {"kind": "text" | "file", "name"}, the header, then the content.
const script = `
const $ = (id) => document.getElementById(id), say = (text) => { $("text").textContent = text; };
const id = location.pathname.split("/").pop(), key = location.hash.slice(1);
history.replaceState(null, "", location.pathname);
if (!/^[A-Za-z0-9_-]{43}$/.test(key)) { say("This link is not complete. Ask for a new one."); $("open").hidden = true; }
$("open").onclick = async () => {
  $("open").hidden = true; say("Opening…");
  try {
    const raw = Uint8Array.from(atob(key.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
    const aes = await crypto.subtle.importKey("raw", raw, "AES-GCM", false, ["decrypt"]);
    const answer = await fetch("/v1/links/" + id, { method: "POST" });
    if (answer.status === 404) return say("This link was already opened, cancelled or is too old. If it wasn't you who opened it, tell the sender.");
    if (!answer.ok) { $("open").hidden = false; return say("That didn't work. Try again in a minute."); }
    const data = new Uint8Array(await answer.arrayBuffer());
    const plain = new Uint8Array(await crypto.subtle.decrypt({ name: "AES-GCM", iv: data.slice(0, 12), additionalData: new TextEncoder().encode("passrat-link-v1 " + id) }, aes, data.slice(12)));
    const size = new DataView(plain.buffer).getUint32(0), head = JSON.parse(new TextDecoder().decode(plain.slice(4, 4 + size))), body = plain.slice(4 + size);
    if (head.kind === "file") {
      const link = $("save");
      link.href = URL.createObjectURL(new Blob([body], { type: "application/octet-stream" }));
      link.download = head.name; link.textContent = "Save " + head.name; link.hidden = false;
      say("Save the file now. This link doesn't work again.");
    } else {
      $("value").textContent = new TextDecoder().decode(body); $("value").hidden = false; $("copy").hidden = false;
      $("copy").onclick = async () => { await navigator.clipboard.writeText($("value").textContent); $("copy").textContent = "Copied"; };
      say("Save this now. This link doesn't work again.");
    }
  } catch { say("The content could not be opened. The link may be damaged. Ask for a new one."); }
};`;
const style = `:root{color-scheme:light dark}body{font:17px/1.5 system-ui;max-width:34rem;margin:12vh auto;padding:0 1.2rem}
button,a#save{font:inherit;padding:.6rem 1.1rem;border-radius:.5rem;border:1px solid;background:none;color:inherit;cursor:pointer;text-decoration:none;display:inline-block}
[hidden]{display:none!important}pre{white-space:pre-wrap;overflow-wrap:anywhere;padding:1rem;border:1px solid;border-radius:.5rem}`;

export function page(headers) {
  const nonce = crypto.randomUUID();
  const html = `<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>One-time link</title><style nonce="${nonce}">${style}</style>
<h1>Someone sent you something private</h1><p id="text" role="status">It can be opened once. Open it when you're ready to save it.</p>
<button id="open">Open</button><pre id="value" hidden></pre><button id="copy" hidden>Copy</button><a id="save" hidden></a><script nonce="${nonce}">${script}</script></html>`;
  return new Response(html, { headers: { ...headers, "Content-Type": "text/html; charset=utf-8",
    "Content-Security-Policy": `default-src 'none'; script-src 'nonce-${nonce}'; style-src 'nonce-${nonce}'; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'` } });
}
