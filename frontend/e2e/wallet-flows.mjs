// End-to-end test of every wallet flow in the web app, against the live deployment on Unichain Sepolia.
//
// Drives headless Chrome over the DevTools protocol. The page gets an injected EIP-1193 wallet; every transaction the
// app asks it to send is signed here, in Node, with E2E_PRIVATE_KEY, and sent to the chain. Each step is checked twice:
// in the UI (the success note the app shows) and on chain (the receipt's events and balances).
//
//   E2E_PRIVATE_KEY=0x… [BASE_URL=https://…] [CHROME=…] node e2e/wallet-flows.mjs
//   FROM_STEP=6 SLEEVE_ID=5 …  resumes at the curator console for a sleeve this key already registered
//   VAULT_ONLY=1 …              connect, mint, deposit and withdraw only (no new curator registration)
//
// The key needs a little Unichain Sepolia ETH for gas. Screenshots of every step land in e2e/out/.
import { spawn } from "node:child_process";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  createPublicClient,
  createWalletClient,
  decodeEventLog,
  defineChain,
  formatUnits,
  http,
  parseAbi,
  parseUnits,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";

const BASE = (process.env.BASE_URL ?? "http://localhost:3000").replace(/\/$/, "");
const CHROME = process.env.CHROME ?? "C:/Program Files/Google/Chrome/Application/chrome.exe";
const RPC = process.env.RPC_URL ?? "https://sepolia.unichain.org";
const KEY = process.env.E2E_PRIVATE_KEY;
if (!KEY) throw new Error("set E2E_PRIVATE_KEY (a funded Unichain Sepolia test key)");
const OUT = new URL("./out/", import.meta.url);
mkdirSync(OUT, { recursive: true });

const HOOK = "0x9797C655b26F5Fe344F7119342bcABb6B89c38C0";
const WETH = "0x33B55Bb3d77107391c13A79d1E3BC3042fD9040d";
const USDC = "0xe438F4aB38CE2EB9cf17E449e7D6812D63736397";
const MEAN_REVERT = "0x0ad6"; // prefix of the reference strategy offered as a quick-fill

const chain = defineChain({ id: 1301, name: "Unichain Sepolia", nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 }, rpcUrls: { default: { http: [RPC] } } });
const account = privateKeyToAccount(KEY);
const transport = http(RPC, { retryCount: 8, retryDelay: 1500 });
const pub = createPublicClient({ chain, transport });
const wallet = createWalletClient({ chain, account, transport });
const abi = parseAbi([
  "function balanceOf(address) view returns (uint256)",
  "function balanceOf(address owner, uint256 id) view returns (uint256)",
  "event Deposit(bytes32 indexed poolId, address indexed sender, address indexed to, uint256 amount0, uint256 amount1, uint256 shares)",
  "event Withdraw(bytes32 indexed poolId, address indexed owner, address indexed to, uint256 shares, uint256 amount0, uint256 amount1)",
  "event SleeveRegistered(bytes32 indexed poolId, uint8 indexed sleeveId, address indexed curator, address strategy, uint8 status)",
  "event FeeVoted(bytes32 indexed poolId, uint8 indexed sleeveId, uint24 fee)",
  "event CuratorExitRequested(bytes32 indexed poolId, uint8 indexed sleeveId)",
  "event Transfer(address indexed from, address indexed to, uint256 value)",
  "event Approval(address indexed owner, address indexed spender, uint256 value)",
]);

// ---------------------------------------------------------------- results
const results = [];
const receipts = [];
let step = 0;
function pass(name, detail = "") {
  results.push({ ok: true, name, detail });
  console.log(`  ✓ ${name}${detail ? ` — ${detail}` : ""}`);
}
function fail(name, detail) {
  results.push({ ok: false, name, detail });
  console.log(`  ✗ ${name} — ${detail}`);
  throw new Error(`${name}: ${detail}`);
}
const check = (cond, name, detail = "") => (cond ? pass(name, detail) : fail(name, detail || "assertion failed"));

// ---------------------------------------------------------------- the injected wallet (runs in the page)
const injected = (addr) => `(() => {
  const ADDR = ${JSON.stringify(addr)};
  const RPC = ${JSON.stringify(RPC)};
  const ss = { get: (k) => { try { return sessionStorage.getItem(k); } catch { return null; } }, set: (k, v) => { try { sessionStorage.setItem(k, v); } catch {} } };
  let chainId = ss.get("e2e-chain") || "0x1"; // start on mainnet so the app has to switch
  let connected = ss.get("e2e-connected") === "1";
  const ls = {};
  const emit = (e, v) => (ls[e] || []).forEach((f) => f(v));
  const pending = new Map();
  let n = 0;
  window.__e2eResolve = (id, ok, v) => { const p = pending.get(id); pending.delete(id); ok ? p.res(v) : p.rej(Object.assign(new Error(v.message), { code: v.code })); };
  let rpcId = 0;
  window.ethereum = {
    isE2E: true,
    on: (e, f) => (ls[e] = ls[e] || []).push(f),
    removeListener: (e, f) => (ls[e] = (ls[e] || []).filter((g) => g !== f)),
    async request({ method, params = [] }) {
      window.__e2eLog = (window.__e2eLog || []).concat(method);
      switch (method) {
        case "eth_chainId": return chainId;
        case "net_version": return String(parseInt(chainId, 16));
        case "eth_accounts": return connected ? [ADDR] : [];
        case "eth_requestAccounts": connected = true; ss.set("e2e-connected", "1"); emit("accountsChanged", [ADDR]); return [ADDR];
        case "wallet_switchEthereumChain": chainId = params[0].chainId; ss.set("e2e-chain", chainId); emit("chainChanged", chainId); return null;
        case "wallet_addEthereumChain": return null;
        case "eth_sendTransaction": {
          if (parseInt(chainId, 16) !== 1301) throw Object.assign(new Error("wallet is on the wrong chain"), { code: 4901 });
          const id = ++n;
          const p = new Promise((res, rej) => pending.set(id, { res, rej }));
          window.__e2eSend(JSON.stringify({ id, tx: params[0] }));
          return p;
        }
        default: {
          const r = await fetch(RPC, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: ++rpcId, method, params }) });
          const j = await r.json();
          if (j.error) throw Object.assign(new Error(j.error.message), { code: j.error.code, data: j.error.data });
          return j.result;
        }
      }
    },
  };
})();`;

// ---------------------------------------------------------------- Chrome over CDP
const port = 9400 + Math.floor(Math.random() * 400);
const prof = mkdtempSync(join(tmpdir(), "darwin-e2e-"));
const chrome = spawn(CHROME, ["--headless=new", "--hide-scrollbars", `--remote-debugging-port=${port}`, `--user-data-dir=${prof}`, "--window-size=1440,1000", "about:blank"], { stdio: "ignore" });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let target;
for (let i = 0; i < 100 && !target; i++) {
  try {
    target = (await (await fetch(`http://127.0.0.1:${port}/json`)).json()).find((t) => t.type === "page");
  } catch {}
  if (!target) await sleep(200);
}
const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise((r) => (ws.onopen = r));
let msgId = 0;
const waiting = new Map();
const pageErrors = [];
const send = (method, params = {}) =>
  new Promise((res) => {
    const i = ++msgId;
    waiting.set(i, res);
    ws.send(JSON.stringify({ id: i, method, params }));
  });

ws.onmessage = async (m) => {
  const d = JSON.parse(m.data);
  if (d.id && waiting.has(d.id)) return waiting.get(d.id)(d), waiting.delete(d.id);
  if (d.method === "Runtime.exceptionThrown") pageErrors.push(d.params.exceptionDetails.exception?.description ?? d.params.exceptionDetails.text);
  if (d.method === "Runtime.bindingCalled" && d.params.name === "__e2eSend") {
    const { id, tx } = JSON.parse(d.params.payload);
    try {
      if (tx.from.toLowerCase() !== account.address.toLowerCase()) throw new Error(`asked to sign for ${tx.from}`);
      const hash = await wallet.sendTransaction({ to: tx.to, data: tx.data, value: tx.value ? BigInt(tx.value) : 0n, gas: tx.gas ? BigInt(tx.gas) : undefined });
      receipts.push(hash);
      await send("Runtime.evaluate", { expression: `__e2eResolve(${id}, true, ${JSON.stringify(hash)})` });
    } catch (e) {
      await send("Runtime.evaluate", { expression: `__e2eResolve(${id}, false, ${JSON.stringify({ message: String(e.shortMessage ?? e.message), code: -32000 })})` });
    }
  }
};
await send("Runtime.enable");
await send("Page.enable");
await send("Runtime.addBinding", { name: "__e2eSend" });
await send("Page.addScriptToEvaluateOnNewDocument", { source: injected(account.address) });
await send("Emulation.setDeviceMetricsOverride", { width: 1440, height: 1000, deviceScaleFactor: 1, mobile: false });

const evaluate = async (expression) => {
  const r = await send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true });
  if (r.result?.exceptionDetails) throw new Error(r.result.exceptionDetails.exception?.description ?? "evaluate failed");
  return r.result?.result?.value;
};
const text = () => evaluate("document.body.innerText");
async function waitFor(desc, expr, ms = 90_000) {
  const t0 = Date.now();
  for (;;) {
    if (await evaluate(`!!(${expr})`).catch(() => false)) return;
    if (Date.now() - t0 > ms) {
      await shot(`timeout-${desc.replace(/\W+/g, "-")}`);
      fail(desc, `not seen within ${ms / 1000}s. Page says: ${(await text()).replace(/\s+/g, " ").slice(0, 400)}`);
    }
    await sleep(500);
  }
}
// innerText follows CSS text-transform, so compare case-insensitively
const waitText = (desc, s, ms) => waitFor(desc, `document.body.innerText.toLowerCase().includes(${JSON.stringify(s.toLowerCase())})`, ms);
const btn = (label, sel = "button") => `[...document.querySelectorAll(${JSON.stringify(sel)})].find((b) => b.textContent.trim().startsWith(${JSON.stringify(label)}))`;
async function click(label, sel) {
  await waitFor(`button "${label}" enabled`, `(${btn(label, sel)}) && !(${btn(label, sel)}).disabled`);
  await evaluate(`(${btn(label, sel)}).click()`);
}
async function type(aria, value) {
  await waitFor(`input "${aria}"`, `document.querySelector('input[aria-label="${aria}"]')`);
  await evaluate(`(() => { const el = document.querySelector('input[aria-label="${aria}"]'); const set = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value").set; set.call(el, ${JSON.stringify(value)}); el.dispatchEvent(new Event("input", { bubbles: true })); })()`);
}
async function go(path) {
  await send("Page.navigate", { url: BASE + path });
  await waitFor(`load ${path}`, `document.readyState === "complete"`);
  await sleep(1500);
}
async function shot(name) {
  const r = await send("Page.captureScreenshot", { format: "png" });
  const f = `${String(++step).padStart(2, "0")}-${name}.png`;
  writeFileSync(new URL(f, OUT), Buffer.from(r.result.data, "base64"));
}
async function lastReceipt() {
  const rc = await pub.waitForTransactionReceipt({ hash: receipts[receipts.length - 1] });
  if (rc.status !== "success") fail("receipt", `tx ${rc.transactionHash} reverted`);
  const logs = rc.logs.flatMap((l) => {
    try {
      return [{ address: l.address.toLowerCase(), ...decodeEventLog({ abi, data: l.data, topics: l.topics }) }];
    } catch {
      return [];
    }
  });
  return { rc, logs };
}
async function eventually(read, ok, ms = 30_000) {
  const t = Date.now();
  let v = await read();
  while (!ok(v) && Date.now() - t < ms) {
    await sleep(1500);
    v = await read();
  }
  return v;
}
const shares = () => pub.readContract({ address: HOOK, abi, functionName: "balanceOf", args: [account.address, BigInt(POOL)] });
const erc = (t) => pub.readContract({ address: t, abi, functionName: "balanceOf", args: [account.address] });
const POOL = "0x" + (await (await import("node:fs/promises")).readFile(new URL("../src/lib/deployment.ts", import.meta.url), "utf8")).match(/POOL_ID[^"]*"0x([0-9a-fA-F]{64})"/)[1];

// ---------------------------------------------------------------- flows
const t0 = Date.now();
console.log(`Darwin wallet flows · ${BASE} · wallet ${account.address}`);
const gas0 = await pub.getBalance({ address: account.address });
check(gas0 > parseUnits("0.0005", 18), "wallet has gas", `${formatUnits(gas0, 18)} ETH`);

const FROM = Number(process.env.FROM_STEP ?? 1);
let logs;
let id = process.env.SLEEVE_ID === undefined ? undefined : Number(process.env.SLEEVE_ID);
try {
  console.log("1. Connect and switch network");
  await go("/app/vault");
  await click("Connect wallet");
  await waitText("wallet asks to switch from mainnet", "Switch");
  await shot("wrong-chain");
  await click("Switch network");
  await waitFor("connected on Unichain Sepolia", `document.body.innerText.includes(${JSON.stringify(account.address.slice(0, 6))}) && !document.body.innerText.includes("Switch network")`);
  pass("connected, switched from chain 1 to 1301");
  await shot("connected");

  if (FROM <= 2) {
  console.log("2. Mint test tokens");
  const w0 = await erc(WETH), u0 = await erc(USDC);
  await click("Mint 1 dWETH");
  await waitText("mint dWETH note", "1 dWETH minted.");
  ({ logs } = await lastReceipt());
  check(logs.some((l) => l.eventName === "Transfer" && l.address === WETH.toLowerCase() && l.args.to === account.address && l.args.value === 10n ** 18n), "mint receipt: 1 dWETH to the wallet");
  check((await eventually(() => erc(WETH), (v) => v - w0 === 10n ** 18n)) - w0 === 10n ** 18n, "dWETH balance up by 1");
  await click("Mint 2,000 dUSDC");
  await waitText("mint dUSDC note", "2,000 dUSDC minted.");
  ({ logs } = await lastReceipt());
  check(logs.some((l) => l.eventName === "Transfer" && l.address === USDC.toLowerCase() && l.args.value === 2_000n * 10n ** 6n), "mint receipt: 2,000 dUSDC to the wallet");
  check((await eventually(() => erc(USDC), (v) => v - u0 === 2_000n * 10n ** 6n)) - u0 === 2_000n * 10n ** 6n, "dUSDC balance up by 2,000");
  await shot("minted");

  console.log("3. Deposit any mix: approve, approve, deposit");
  const s0 = await shares();
  await click("Deposit", ".seg-opt");
  await type("dWETH amount", "0.03");
  await type("dUSDC amount", "60");
  await click("Approve dWETH");
  await waitText("approve dWETH note", "dWETH approved.");
  ({ logs } = await lastReceipt());
  check(logs.some((l) => l.eventName === "Approval" && l.args.spender.toLowerCase() === HOOK.toLowerCase() && l.args.value === parseUnits("0.03", 18)), "approved exactly 0.03 dWETH to the hook");
  await click("Approve dUSDC");
  await waitText("approve dUSDC note", "dUSDC approved.");
  ({ logs } = await lastReceipt());
  check(logs.some((l) => l.eventName === "Approval" && l.args.value === parseUnits("60", 6)), "approved exactly 60 dUSDC to the hook");
  await shot("approved");
  await click("Deposit", "button.btn-primary");
  await waitText("deposit note", "Deposited.");
  ({ logs } = await lastReceipt());
  const dep = logs.find((l) => l.eventName === "Deposit");
  check(dep && dep.args.amount0 === parseUnits("0.03", 18) && dep.args.amount1 === parseUnits("60", 6), "Deposit event with both amounts");
  const s1 = await eventually(shares, (v) => v - s0 === dep.args.shares);
  check(s1 - s0 === dep.args.shares && dep.args.shares > 0n, "shares minted to the wallet", `${formatUnits(dep.args.shares, 12)} shares`);
  await shot("deposited");

  console.log("4. Withdraw in kind");
  const w1 = await erc(WETH), u1 = await erc(USDC);
  await click("Withdraw", ".seg-opt");
  await type("Shares to redeem", "5");
  await waitText("withdraw quote", "Shares remaining");
  await click("Withdraw", "button.btn-primary");
  await waitText("withdraw note", "Withdrawn.");
  ({ logs } = await lastReceipt());
  const wd = logs.find((l) => l.eventName === "Withdraw");
  check(wd && wd.args.shares === parseUnits("5", 12), "Withdraw event for 5 shares");
  check(s1 - (await eventually(shares, (v) => s1 - v === parseUnits("5", 12))) === parseUnits("5", 12), "5 shares burned");
  const gotW = (await eventually(() => erc(WETH), (v) => v - w1 === wd.args.amount0)) - w1;
  const gotU = (await eventually(() => erc(USDC), (v) => v - u1 === wd.args.amount1)) - u1;
  check(gotW === wd.args.amount0 && gotU === wd.args.amount1 && gotW > 0n && gotU > 0n, "paid out in kind", `${formatUnits(gotW, 18)} dWETH + ${formatUnits(gotU, 6)} dUSDC`);
  await shot("withdrawn");

  if (process.env.VAULT_ONLY) throw Object.assign(new Error("vault-only"), { done: true });
  console.log("5. Register as a curator");
  await go("/app/curate");
  await waitText("register form", "Strategy contract address");
  await click("Mean Revert", "button.linkbtn");
  await waitText("strategy check passes", "Answers proposeRanges");
  await click("use minimum", "button.linkbtn");
  await type("Performance fee in percent", "10");
  await shot("register-form");
  await click("Register and start probation");
  await waitText("register note", "Registered.");
  ({ logs } = await lastReceipt());
  const reg = logs.find((l) => l.eventName === "SleeveRegistered");
  check(reg && reg.args.curator.toLowerCase() === account.address.toLowerCase() && reg.args.status === 1 && reg.args.strategy.toLowerCase().startsWith(MEAN_REVERT), "SleeveRegistered: this wallet, probation, Mean Revert strategy", `sleeve #${reg?.args.sleeveId}`);
  id = reg.args.sleeveId;
  await waitText("curate page shows the tracker", "Your sleeve #" + id);
  await shot("probation-tracker");

  }
  if (id === undefined) fail("sleeve id", "set SLEEVE_ID when FROM_STEP > 5");
  console.log("6. Curator console");
  await go(`/app/curator/${id}`);
  await waitText("console", "Curator console");
  await type("Fee vote in percent", "0.5");
  await click("Vote");
  await waitText("vote note", "Vote recorded.");
  ({ logs } = await lastReceipt());
  check(logs.some((l) => l.eventName === "FeeVoted" && l.args.sleeveId === id && l.args.fee === 5000), "FeeVoted 0.50% (5000 pips)");
  check(await evaluate(`(${btn("Claim")}).disabled`), "claim is disabled with nothing vested");
  await click("Request exit");
  await waitText("exit note", "Exit requested.");
  ({ logs } = await lastReceipt());
  check(logs.some((l) => l.eventName === "CuratorExitRequested" && l.args.sleeveId === id), "CuratorExitRequested");
  await waitText("exit button locks", "Exit requested: retires at the next settlement");
  await shot("console");

  console.log("7. The new curator shows up in the app");
  await go("/app/leaderboard");
  await waitText("leaderboard lists the sleeve", `Mean Revert #${id}`);
  pass("leaderboard lists the new probation sleeve", `Mean Revert #${id}`);
  await shot("leaderboard");
} catch (e) {
  if (e.done) console.log("VAULT_ONLY: stopped after the vault flows");
  else {
    console.log(`\nFAILED: ${e.message}`);
    process.exitCode = 1;
  }
} finally {
  if (pageErrors.length) console.log(`page errors:\n  ${pageErrors.join("\n  ")}`);
  const gas = gas0 - (await pub.getBalance({ address: account.address }));
  const report = { base: BASE, wallet: account.address, seconds: Math.round((Date.now() - t0) / 1000), gasSpentEth: formatUnits(gas, 18), txs: receipts, results, pageErrors };
  writeFileSync(new URL("report.json", OUT), JSON.stringify(report, null, 2));
  console.log(`\n${results.filter((r) => r.ok).length}/${results.length} checks passed · ${receipts.length} txs · ${formatUnits(gas, 18)} ETH gas · e2e/out/report.json`);
  ws.close();
  chrome.kill();
}
