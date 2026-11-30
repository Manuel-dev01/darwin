// Browser sweep of every screen: desktop (1440) and mobile (390), without a wallet and with a connected one.
// Flags console/page errors, failed requests, horizontal overflow (and which elements spill), loading states that
// never resolve, error banners, dead controls (an enabled button whose click changes nothing), broken links.
// Screenshots land in e2e/out/sweep/. Transaction buttons are not clicked here; e2e/wallet-flows.mjs runs those.
//
//   [BASE_URL=https://darwin-hook.vercel.app] [CHROME=…] node e2e/sweep.mjs
import { mkdirSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { chromium } from "playwright-core";

const BASE = (process.env.BASE_URL ?? "http://localhost:3000").replace(/\/$/, "");
const CHROME = process.env.CHROME ?? "C:/Program Files/Google/Chrome/Application/chrome.exe";
const OUT = new URL("./out/sweep/", import.meta.url);
const out = (f) => fileURLToPath(new URL(f, OUT));
mkdirSync(OUT, { recursive: true });

const ROUTES = ["/", "/research", "/app", "/app/leaderboard", "/app/curator/0", "/app/curator/4", "/app/curator/5", "/app/curator/99", "/app/epochs", "/app/vault", "/app/curate", "/does-not-exist"];
const VIEWPORTS = [
  { name: "desktop", width: 1440, height: 900, scheme: "light" },
  { name: "mobile", width: 390, height: 844, scheme: "dark" },
];
// clicking these sends or prepares a transaction, or leaves the site; wallet-flows.mjs covers them
const TX = /^(Deposit|Withdraw|Approve|Mint|Register|Vote|Claim|Request exit|Confirm|Switch|Connect wallet|Install)/;
const ADDR = "0x33F827C02694a43E8e3D0eE567ac29AF5EedB077";
const wallet = (addr) => `(() => {
  const ls = {}; let chainId = "0x515";
  window.ethereum = { isE2E: true,
    on: (e, f) => (ls[e] = ls[e] || []).push(f), removeListener: (e, f) => (ls[e] = (ls[e] || []).filter((g) => g !== f)),
    async request({ method, params = [] }) {
      if (method === "eth_chainId") return chainId;
      if (method === "eth_accounts" || method === "eth_requestAccounts") return [${JSON.stringify(addr)}];
      if (method === "wallet_switchEthereumChain") { chainId = params[0].chainId; (ls.chainChanged || []).forEach((f) => f(chainId)); return null; }
      if (method === "eth_sendTransaction") throw Object.assign(new Error("sweep wallet does not sign"), { code: 4001 });
      const r = await fetch("https://sepolia.unichain.org", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }) });
      const j = await r.json(); if (j.error) throw Object.assign(new Error(j.error.message), j.error); return j.result;
    } };
})();`;

const issues = [];
const add = (where, kind, detail) => {
  issues.push({ where, kind, detail });
  console.log(`  ✗ [${kind}] ${detail}`);
};

const browser = await chromium.launch({ executablePath: CHROME, headless: true });
const linkCache = new Map();

async function checkLink(href) {
  if (linkCache.has(href)) return linkCache.get(href);
  let st = 0;
  try {
    for (let k = 0; k < 2 && (st === 0 || st >= 500 || st === -1); k++) {
      const r = await fetch(href, { method: "GET", redirect: "follow", headers: { "user-agent": "Mozilla/5.0 darwin-sweep" }, signal: AbortSignal.timeout(30_000) }).catch(() => null);
      st = r ? r.status : -1;
    }
  } catch (e) {
    st = -1;
  }
  linkCache.set(href, st);
  return st;
}

async function sweep(vp, withWallet) {
  const label = `${vp.name}${withWallet ? "+wallet" : ""}`;
  const ctx = await browser.newContext({ viewport: { width: vp.width, height: vp.height }, colorScheme: vp.scheme, isMobile: vp.width < 600, hasTouch: vp.width < 600 });
  if (withWallet) await ctx.addInitScript(wallet(ADDR));
  for (const route of ROUTES) {
    const where = `${label} ${route}`;
    console.log(`${where}`);
    const page = await ctx.newPage();
    const errs = [];
    page.on("console", (m) => m.type() === "error" && errs.push(`${m.text()} ${m.location()?.url ?? ""}`));
    page.on("pageerror", (e) => errs.push(String(e)));
    page.on("requestfailed", (r) => !/favicon|__nextjs|_next\/webpack-hmr/.test(r.url()) && r.failure()?.errorText !== "net::ERR_ABORTED" && errs.push(`request failed: ${r.url()} ${r.failure()?.errorText}`));
    page.on("response", (r) => r.status() >= 400 && !r.url().includes("does-not-exist") && errs.push(`HTTP ${r.status()} ${r.url()}`));
    const resp = await page.goto(BASE + route, { waitUntil: "load", timeout: 60_000 });
    if (route === "/does-not-exist") {
      if (resp.status() !== 404) add(where, "routing", `unknown route returned ${resp.status()}`);
    }
    // let live data arrive: wait until skeletons and "loading" copy are gone (or give up and report it)
    const settled = await page
      .waitForFunction(() => !document.querySelector(".skel") && !/loading…|reading unichain sepolia/i.test(document.body.innerText), null, { timeout: 25_000 })
      .then(() => true)
      .catch(() => false);
    if (!settled) {
      const left = await page.evaluate(() => [document.querySelectorAll(".skel").length, (document.body.innerText.match(/[^\n]*(loading…|reading unichain sepolia)[^\n]*/gi) || []).slice(0, 3)]);
      add(where, "loading", `still loading after 25s: ${left[0]} skeletons, text ${JSON.stringify(left[1])}`);
    }
    await page.waitForTimeout(1200);
    const text = await page.evaluate(() => document.body.innerText);
    for (const bad of [/RPC error/i, /something went wrong/i, /unhandled/i, /\bNaN\b/, /undefined/, /Infinity/, /\[object Object\]/]) {
      const m = text.match(new RegExp(`[^\\n]*${bad.source}[^\\n]*`, bad.flags));
      if (m) add(where, "content", `suspicious text: "${m[0].trim().slice(0, 140)}"`);
    }

    // overflow: page-level and per element (ignoring elements inside a horizontal scroller)
    const ov = await page.evaluate(() => {
      const W = document.documentElement.clientWidth;
      const res = { scrollWidth: document.documentElement.scrollWidth, W, spills: [] };
      const scroller = (el) => {
        for (let p = el.parentElement; p; p = p.parentElement) {
          const s = getComputedStyle(p);
          if (/(auto|scroll|hidden|clip)/.test(s.overflowX) && p !== document.body && p !== document.documentElement) return true;
        }
        return false;
      };
      for (const el of document.querySelectorAll("body *")) {
        const r = el.getBoundingClientRect();
        if (!r.width || getComputedStyle(el).position === "fixed") continue;
        if (r.right > W + 1 || r.left < -1) {
          if (scroller(el)) continue;
          if (el.closest(".stage, .stage-wrap")) continue; // the 3D stage labels are clipped by design
          const id = el.tagName.toLowerCase() + (el.className && typeof el.className === "string" ? "." + el.className.trim().split(/\s+/).slice(0, 2).join(".") : "");
          res.spills.push(`${id} [${Math.round(r.left)}..${Math.round(r.right)}] "${(el.innerText || "").trim().slice(0, 40)}"`);
        }
      }
      res.spills = [...new Set(res.spills)].slice(0, 8);
      return res;
    });
    if (ov.scrollWidth > ov.W + 1) add(where, "overflow", `page scrolls horizontally: ${ov.scrollWidth} > ${ov.W}`);
    if (ov.spills.length) add(where, "spill", ov.spills.join(" | "));

    await page.screenshot({ path: out(`${label}${route.replace(/\//g, "_") || "_home"}.png`), fullPage: route !== "/" });

    // links
    const links = await page.evaluate(() => [...document.querySelectorAll("a[href]")].map((a) => ({ href: a.href, text: a.innerText.trim().slice(0, 30), hash: a.getAttribute("href") })));
    for (const l of links) {
      if (l.hash?.startsWith("#")) {
        const ok = await page.evaluate((h) => !!document.getElementById(h.slice(1)), l.hash);
        if (!ok) add(where, "link", `anchor ${l.hash} ("${l.text}") has no target`);
        continue;
      }
      if (!/^https?:/.test(l.href)) continue;
      const st = await checkLink(l.href);
      if (st >= 400 || st === -1) add(where, "link", `${l.href} ("${l.text}") → ${st}`);
    }

    // controls: click each enabled non-transaction button; flag the ones whose click changes nothing
    const n = await page.evaluate(() => document.querySelectorAll("button").length);
    for (let i = 0; i < n; i++) {
      const b = page.locator("button").nth(i);
      const info = await b.evaluate((el) => ({ text: el.innerText.trim().replace(/\s+/g, " ").slice(0, 40), disabled: el.disabled, visible: !!el.getClientRects().length && getComputedStyle(el).visibility !== "hidden", pressed: el.getAttribute("aria-pressed") === "true" || el.getAttribute("aria-selected") === "true" })).catch(() => null);
      if (!info || info.disabled || !info.visible || info.pressed || TX.test(info.text)) continue;
      const before = await page.evaluate(() => {
        window.__mut = 0;
        window.__mo?.disconnect();
        window.__mo = new MutationObserver((m) => (window.__mut += m.length));
        window.__mo.observe(document.body, { subtree: true, childList: true, attributes: true, characterData: true });
        return [location.href, document.documentElement.dataset.theme ?? ""];
      });
      try {
        await b.click({ timeout: 5000 });
      } catch (e) {
        add(where, "control", `button "${info.text}" not clickable: ${String(e.message).split("\n")[0]}`);
        continue;
      }
      await page.waitForTimeout(600);
      const after = await page.evaluate(() => [location.href, document.documentElement.dataset.theme ?? "", window.__mut]);
      if (after[0] === before[0] && after[1] === before[1] && after[2] === 0) add(where, "dead", `button "${info.text}" changes nothing`);
      if (after[0] !== before[0]) {
        await page.goto(BASE + route, { waitUntil: "load" });
        await page.waitForTimeout(2500);
      }
    }
    // the unknown-route probe is supposed to 404
    const real = errs.filter((e) => !(route === "/does-not-exist" && /status of 404/.test(e)));
    if (real.length) add(where, "console", [...new Set(real)].slice(0, 6).join(" | "));
    await page.close();
  }

  // the landing scroll chapters
  const page = await ctx.newPage();
  await page.goto(BASE + "/", { waitUntil: "load" });
  await page.waitForTimeout(4000);
  for (let c = 0; c < 7; c++) {
    await page.evaluate((y) => window.scrollTo(0, y), c * vp.height + 40);
    await page.waitForTimeout(1500);
    await page.screenshot({ path: out(`${label}_landing_ch${c}.png`) });
  }
  await page.close();
  await ctx.close();
}

const t0 = Date.now();
console.log(`sweep ${BASE}`);
for (const vp of VIEWPORTS) for (const w of [false, true]) await sweep(vp, w);
await browser.close();
writeFileSync(new URL("report.json", OUT), JSON.stringify({ base: BASE, seconds: Math.round((Date.now() - t0) / 1000), issues }, null, 2));
console.log(`\n${issues.length} issue(s) · ${Math.round((Date.now() - t0) / 1000)} s · e2e/out/sweep/report.json`);
process.exitCode = issues.length ? 1 : 0;
