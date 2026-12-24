// Turns on alerts in a real Chrome, with the real Worker on this Mac and Google's push service. Everything else is made up.
// PLAYWRIGHT=<playwright-core> node Tests/phone/alerts.mjs, which plays the phone and runs `testRealPush` as the Mac.
import { spawn } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { rm } from "node:fs/promises";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
const need = createRequire(new URL("../../worker/package.json", import.meta.url)), { createTestHarness } = await import(need.resolve("wrangler"));
const { chromium } = need(process.env.PLAYWRIGHT), folder = mkdtempSync(join(tmpdir(), "passrat-alerts-")), profile = join(folder, "chrome");
const wait = async (check, what) => { for (let i = 0; i < 240; i++) { const found = await check(); if (found) return found; await new Promise((done) => setTimeout(done, 500)); } throw new Error("no " + what); };
const text = (name) => (existsSync(join(folder, name)) ? readFileSync(join(folder, name), "utf8") : null);
const server = createTestHarness({ workers: [{ configPath: new URL("../../worker/wrangler.jsonc", import.meta.url).pathname }] });
let browser, mac;
try {
  const { url } = await server.listen(), { VAULT } = await server.getWorker().getEnv();
  mac = spawn("swift", ["test", "--skip-build", "--filter", "PhoneAlertTests/testRealPush"], { cwd: new URL("../..", import.meta.url).pathname, env: { ...process.env, PHONE_ALERTS: folder }, stdio: "ignore" });
  const code = (await wait(() => text("address"), "address")).split("#")[1];
  browser = await chromium.launchPersistentContext(profile, { channel: "chrome", headless: false, args: ["--window-position=3000,3000"], ignoreDefaultArgs: ["--disable-background-networking", "--disable-component-update"] });
  await browser.grantPermissions(["notifications"], { origin: new URL(url).origin });
  const tab = await browser.newPage(); await tab.goto(new URL("/phone#" + code, url).href);
  const id = await wait(async () => { const file = (await import("node:fs")).readdirSync(folder).find((name) => /^phone-.*json$/.test(name)); return file?.slice(6, -5); }, "invite");
  await VAULT.put(`passrat/phone-${id}.json`, text(`phone-${id}.json`));
  await tab.click("#turnon"); await tab.waitForFunction(() => !document.getElementById("done").hidden || document.getElementById("problem").textContent, null, { timeout: 60000 });
  console.log("page:", (await tab.textContent("#problem")) || "number " + (await tab.textContent("#number")));
  writeFileSync(join(folder, `phone-${id}.bin`), Buffer.from(await (await VAULT.get(`passrat/phone-${id}.bin`)).arrayBuffer()));
  console.log("mac: number", await wait(() => text("sent"), "alert from the Mac"));
  const shown = await wait(async () => { const all = await tab.evaluate(async () => (await (await navigator.serviceWorker.ready).getNotifications()).map((n) => n.body)); return all.length >= 2 && all; }, "notifications");
  console.log("shown:", shown);
  await tab.evaluate(async () => { const worker = await navigator.serviceWorker.ready; for (const n of await worker.getNotifications()) n.close(); await (await worker.pushManager.getSubscription()).unsubscribe(); });
} finally { await browser?.close(); mac?.kill(); await server.close(); await rm(folder, { recursive: true, force: true }); }
