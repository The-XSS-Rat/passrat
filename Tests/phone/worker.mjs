// Runs the real Worker on this Mac with an empty bucket, for a test of the iPhone app. Prints the Worker's address and
// the port of a stand-in for R2 on the same bucket, for the Mac side in PhoneTests.swift. Made-up data only.
import { createHash } from "node:crypto";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { pathToFileURL } from "node:url";

const root = new URL("../../worker/", import.meta.url);
const { createTestHarness } = await import(pathToFileURL(createRequire(new URL("package.json", root)).resolve("wrangler")));
const server = createTestHarness({ workers: [{ configPath: new URL("wrangler.jsonc", root).pathname }] });
const { url } = await server.listen(), vault = (await server.getWorker().getEnv()).VAULT;

const bucket = createServer(async (ask, answer) => {
  const address = new URL(ask.url, "http://localhost"), name = decodeURIComponent(address.pathname).replace(/^\/passrat\/?/, "");
  const end = (status, body = "", headers = {}) => { answer.writeHead(status, headers); answer.end(ask.method === "HEAD" ? "" : body); };
  try {
    const parts = [];
    for await (const part of ask) parts.push(part);
    if (ask.method === "PUT") { await vault.put(name, Buffer.concat(parts)); return end(200); }
    if (ask.method === "DELETE") { await vault.delete(name); return end(204); }
    if (!name) {
      const { objects } = await vault.list({ prefix: address.searchParams.get("prefix") ?? "" });
      return end(200, "<R>" + objects.map((o) => `<Contents><Key>${o.key}</Key></Contents>`).join("") + "</R>");
    }
    const found = await vault.get(name);
    if (!found) return end(404);
    const data = Buffer.from(await found.arrayBuffer()), tag = `"${createHash("md5").update(data).digest("hex")}"`;
    if (ask.headers["if-none-match"] === tag) return end(304);
    end(200, data, { ETag: tag });
  } catch (error) { end(500, String(error)); }
});
bucket.listen(0, "127.0.0.1", () => console.log(`${url} ${bucket.address().port}`));
