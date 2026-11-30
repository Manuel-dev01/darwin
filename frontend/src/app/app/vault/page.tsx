"use client";
import { Suspense, useEffect, useRef, useState } from "react";
import { useSearchParams } from "next/navigation";
import { keepPreviousData, useQuery } from "@tanstack/react-query";
import { formatUnits, parseUnits, type Abi, type Address } from "viem";
import { darwinHookAbi, mockErc20Abi } from "@/abi/generated";
import { publicClient } from "@/lib/chain";
import { D, POOL_KEY, SHARE_DECIMALS, TOKENS } from "@/lib/deployment";
import { usePool, type Snapshot } from "@/lib/pool";
import { useUser } from "@/lib/user";
import { explain, useTx, useWallet } from "@/lib/wallet";
import { num, pct, units, usd } from "@/lib/format";
import { deviationBps, sharesForValue, valueForShares, valueRaw } from "@/lib/math";
import { TxNote } from "@/components/TxNote";
import { gateBps, offOracle } from "@/components/ui";
import { WalletButton } from "@/components/AppShell";

const hookAbi = darwinHookAbi as Abi;
const ercAbi = mockErc20Abi as Abi;

function parse(v: string, d: number): bigint {
  try {
    const clean = v.replace(/,/g, "").trim();
    return clean ? parseUnits(clean as `${number}`, d) : 0n;
  } catch {
    return -1n;
  }
}

// useSearchParams needs a Suspense boundary for the static build
export default function VaultPage() {
  return (
    <Suspense fallback={<div className="skel" style={{ height: 320 }} />}>
      <Vault />
    </Suspense>
  );
}

function Vault() {
  const [tab, setTab] = useState<"deposit" | "withdraw">("deposit");
  const q = useSearchParams();
  const qTab = q.get("tab");
  useEffect(() => {
    if (qTab === "withdraw" || qTab === "deposit") setTab(qTab);
  }, [qTab]);
  const { data: p } = usePool();
  const w = useWallet();
  const user = useUser(w.address);
  const gated = !!p && offOracle(p);
  const depositsPaused = !!p && (!p.oracleFresh || !p.oraclePrice || p.state.phase !== 0 || gated);

  return (
    <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(min(100%, 420px), 1fr))", gap: 48, alignItems: "start" }}>
      <section className="stack" style={{ gap: 20, maxWidth: 620 }}>
        <h1>Vault</h1>
        <div className="seg" role="tablist" style={{ alignSelf: "flex-start" }}>
          <button className="seg-opt" style={{ padding: "9px 18px", fontSize: 14 }} aria-pressed={tab === "deposit"} onClick={() => setTab("deposit")}>
            Deposit{depositsPaused ? " · paused" : ""}
          </button>
          <button className="seg-opt" style={{ padding: "9px 18px", fontSize: 14 }} aria-pressed={tab === "withdraw"} onClick={() => setTab("withdraw")}>
            Withdraw
          </button>
        </div>
        {!p ? (
          <div className="skel" style={{ height: 220 }} />
        ) : tab === "deposit" ? (
          depositsPaused ? (
            <div className="stack" style={{ border: "2px solid var(--color-accent)", padding: 20, gap: 10 }}>
              <h4>{!p.oracleFresh ? "Deposits are paused while the oracle is stale" : gated ? "Deposits wait for the pool to return near Chainlink" : "Deposits are paused while capital is reallocated"}</h4>
              <p className="small mute">
                {!p.oracleFresh
                  ? "Shares are priced from the Chainlink mark, so new deposits wait for a fresh price. Your existing position is unaffected and can be withdrawn now."
                  : gated
                    ? `The pool price${(gateBps(p).spot ?? 0) <= p.config.maxOracleDevBps ? "'s 5-minute average" : ""} is more than ${p.config.maxOracleDevBps / 100}% from Chainlink, so a deposit could be priced against a stale pool. The next arbitrage swap closes the gap; the average follows within a few minutes. Withdrawals stay open.`
                    : "The epoch just settled and Reactive is moving capital between sleeves. Deposits reopen when that finishes, usually within a minute. Withdrawals stay open."}
              </p>
              <button className="btn btn-primary btn-left" style={{ alignSelf: "flex-start" }} onClick={() => setTab("withdraw")}>
                Go to withdraw →
              </button>
            </div>
          ) : (
            <Deposit p={p} />
          )
        ) : (
          <Withdraw p={p} />
        )}
      </section>

      <aside className="stack" style={{ gap: 28 }}>
        <section className="stack" style={{ gap: 10 }}>
          <div className="rule-b" style={{ paddingBottom: 8 }}>
            <h4>Your position</h4>
          </div>
          {!w.address ? (
            <div className="stack" style={{ gap: 10, alignItems: "flex-start" }}>
              <span className="small mute">Connect a wallet on Unichain Sepolia to deposit, withdraw and see your shares.</span>
              <WalletButton />
            </div>
          ) : !user.data || !p ? (
            <div className="skel" style={{ height: 60 }} />
          ) : (
            <>
              <div className="row wrapflex" style={{ gap: 28 }}>
                <div>
                  <h6 className="mute">Shares</h6>
                  <span className="big">{units(user.data.shares, SHARE_DECIMALS, 2)}</span>
                </div>
                <div>
                  <h6 className="mute">Value</h6>
                  <span className="big">≈ {usd(valueForShares(user.data.shares, p.state.totalShares, p.nav), 2)}</span>
                </div>
                <div>
                  <h6 className="mute">Of the vault</h6>
                  <span className="big">{p.state.totalShares ? pct(Number(user.data.shares) / Number(p.state.totalShares), 2) : "—"}</span>
                </div>
              </div>
              <span className="small mute">
                Exposure follows the sleeves:{" "}
                {p.sleeves
                  .filter((s) => s.value > 0n && s.status !== "Probation")
                  .sort((a, b) => Number(b.value - a.value))
                  .map((s) => `${s.info.short} ${pct(Number(s.value) / Number(p.nav))}`)
                  .join(" · ")}
              </span>
            </>
          )}
        </section>
        <Mint />
      </aside>
    </div>
  );
}

function Deposit({ p }: { p: Snapshot }) {
  const w = useWallet();
  const user = useUser(w.address);
  const [a0s, setA0] = useState("");
  const [a1s, setA1] = useState("");
  const ap0 = useTx();
  const ap1 = useTx();
  const dep = useTx();
  const [quoteErr, setQuoteErr] = useState<string>();
  const [quoting, setQuoting] = useState(false);
  const cleared = useRef(false); // the app's own reset after a deposit is not a user edit
  const a0 = parse(a0s, 18), a1 = parse(a1s, 6);
  // editing the amounts starts a fresh deposit: clear the previous run's notes and errors
  useEffect(() => {
    if (cleared.current) return void (cleared.current = false);
    setQuoteErr(undefined);
    if (dep.status === "success" || dep.status === "reverted") dep.reset();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [a0s, a1s]);
  const bad = a0 < 0n || a1 < 0n;
  const price = p.oraclePrice!;
  const value = bad ? 0 : valueRaw(a0, a1, price);
  const estShares = bad ? 0n : sharesForValue(BigInt(Math.floor(value)), p.state.totalShares, p.nav);
  const u = user.data;
  const need0 = !!u && a0 > 0n && u.wethAllow < a0;
  const need1 = !!u && a1 > 0n && u.usdcAllow < a1;
  const over = !!u && (a0 > u.weth || a1 > u.usdc);
  const dev = deviationBps(p.poolPrice, price);
  const busy = quoting || [ap0, ap1, dep].some((t) => t.status === "wallet" || t.status === "confirming");
  const loadingUser = !!w.address && !u;

  const submit = async () => {
    if (!w.address || busy || !u) return;
    if (need0) return void ap0.run({ address: D.weth, abi: ercAbi, functionName: "approve", args: [D.hook, a0] });
    if (need1) return void ap1.run({ address: D.usdc, abi: ercAbi, functionName: "approve", args: [D.hook, a1] });
    setQuoteErr(undefined);
    setQuoting(true);
    let result: bigint;
    try {
      // exact share count first (the hook prices against payout NAV), then 0.5% tolerance for price moves
      ({ result } = await publicClient.simulateContract({ address: D.hook, abi: darwinHookAbi, functionName: "deposit", args: [POOL_KEY, a0, a1, 0n, w.address], account: w.address }));
    } catch (e) {
      setQuoteErr(explain(e));
      return;
    } finally {
      setQuoting(false);
    }
    const r = await dep.run({ address: D.hook, abi: hookAbi, functionName: "deposit", args: [POOL_KEY, a0, a1, (result * 995n) / 1000n, w.address] });
    if (r) {
      ap0.reset();
      ap1.reset();
      cleared.current = true;
      setA0("");
      setA1("");
    }
  };

  const cta = !w.address ? null : w.wrongChain ? "Switch to Unichain Sepolia" : loadingUser ? "Loading your balances…" : bad ? "Invalid amount" : a0 === 0n && a1 === 0n ? "Enter an amount" : over ? "Not enough balance" : need0 ? "Approve dWETH" : need1 ? "Approve dUSDC" : "Deposit";
  const field = (label: string, val: string, set: (v: string) => void, balance: bigint | undefined, dec: number, sym: string) => (
    <div className="field line-b" style={{ padding: "16px 0" }}>
      <label>
        <span>{label}</span>
        <span>
          Balance {balance === undefined ? "—" : units(balance, dec, dec === 18 ? 4 : 2)}
          {balance !== undefined && (
            <>
              {" · "}
              <button className="linkbtn" onClick={() => set(formatUnits(balance, dec))}>
                Max
              </button>
            </>
          )}
        </span>
      </label>
      <div className="row">
        <input className="input input-big" inputMode="decimal" placeholder="0.0" value={val} onChange={(e) => set(e.target.value)} aria-label={`${sym} amount`} />
        <span className="unit" style={{ alignSelf: "stretch" }}>
          {sym}
        </span>
      </div>
    </div>
  );

  return (
    <>
      <div className="rule">
        {field("dWETH", a0s, setA0, u?.weth, 18, "dWETH")}
        {field("dUSDC", a1s, setA1, u?.usdc, 6, "dUSDC")}
        <span className="xs mute" style={{ display: "block", padding: "8px 0" }}>
          Any mix of the two tokens. Both are valued at the Chainlink price; withdrawals pay out in kind.
        </span>
      </div>
      <div className="surface stack small" style={{ padding: 16, gap: 8 }}>
        <h6 className="mute">Preview</h6>
        <div className="between"><span className="mute">Value at Chainlink mark</span><strong>{usd(value, 2)}</strong></div>
        <div className="between"><span className="mute">You receive (estimate)</span><strong>≈ {units(estShares, SHARE_DECIMALS, 2)} shares</strong></div>
        <div className="between"><span className="mute">Share price</span><strong>{num(Number(valueForShares(10n ** 12n, p.state.totalShares, p.nav)) / 1e6, 4)} dUSDC</strong></div>
        <div className="between"><span className="mute">Pool vs Chainlink</span><strong className={dev > p.config.maxOracleDevBps ? "neg" : undefined}>{num(dev, 0)} bps (limit {p.config.maxOracleDevBps})</strong></div>
      </div>
      <ol className="stack" style={{ listStyle: "none", margin: 0, padding: 0, gap: 8 }}>
        {[
          { n: 1, t: "Approve dWETH", done: !!u && !need0 && a0 > 0n, skip: a0 === 0n, tx: ap0 },
          { n: 2, t: "Approve dUSDC", done: !!u && !need1 && a1 > 0n, skip: a1 === 0n, tx: ap1 },
          { n: 3, t: "Deposit", done: dep.status === "success" && a0 === 0n && a1 === 0n, skip: false, tx: dep },
        ].map((s) => (
          <li key={s.n} className="line-b small" style={{ display: "grid", gridTemplateColumns: "28px 1fr auto", gap: 10, alignItems: "center", padding: "10px 0" }}>
            <span style={{ width: 22, height: 22, display: "grid", placeItems: "center", fontSize: 12, fontWeight: 600, border: "1px solid var(--color-text)", background: s.done ? "var(--color-text)" : "transparent", color: s.done ? "var(--color-bg)" : "var(--color-text)" }}>{s.n}</span>
            <span className={s.skip ? "mute" : undefined}>{s.t}</span>
            <span className="xs mute">{s.skip ? "not needed" : s.tx.status === "wallet" ? "waiting for wallet" : s.tx.status === "confirming" ? "confirming" : s.done ? "done" : ""}</span>
          </li>
        ))}
      </ol>
      <TxNote t={ap0} ok="dWETH approved." />
      <TxNote t={ap1} ok="dUSDC approved." />
      <TxNote t={dep} ok="Deposited. Your shares are in your wallet; the new capital joins the sleeves at the next settlement." />
      {quoteErr && (
        <div className="stack small" style={{ border: "2px solid var(--color-accent)", padding: "10px 12px", gap: 4 }} role="alert">
          <strong className="neg">Deposit would revert</strong>
          <span>{quoteErr}</span>
        </div>
      )}
      {!w.address ? (
        <WalletButton />
      ) : (
        <button
          className="btn btn-primary btn-block"
          disabled={busy || (!w.wrongChain && (loadingUser || bad || (a0 === 0n && a1 === 0n) || over))}
          onClick={() => (w.wrongChain ? w.switchChain() : submit())}
        >
          {quoting ? "Checking…" : busy ? "Confirm in wallet…" : cta}
        </button>
      )}
    </>
  );
}

function Withdraw({ p }: { p: Snapshot }) {
  const w = useWallet();
  const user = useUser(w.address);
  const [ss, setS] = useState("");
  const t = useTx();
  const shares = parse(ss, SHARE_DECIMALS);
  const u = user.data;
  const over = !!u && shares > u.shares;
  const quote = useQuery({
    queryKey: ["wq", w.address, shares.toString(), p.block.toString()],
    enabled: !!w.address && shares > 0n && !over,
    placeholderData: (prev, q) => (q && (q.queryKey[2] as string) === shares.toString() ? prev : undefined),
    retry: false,
    queryFn: async () => {
      const { result } = await publicClient.simulateContract({ address: D.hook, abi: darwinHookAbi, functionName: "withdraw", args: [POOL_KEY, shares, 0n, 0n, w.address as Address], account: w.address as Address });
      return result;
    },
  });
  const price = p.oraclePrice ?? p.poolPrice;
  const busy = t.status === "wallet" || t.status === "confirming";
  const submit = async () => {
    if (!quote.data || !w.address) return;
    const [o0, o1] = quote.data;
    const r = await t.run({ address: D.hook, abi: hookAbi, functionName: "withdraw", args: [POOL_KEY, shares, (o0 * 995n) / 1000n, (o1 * 995n) / 1000n, w.address] });
    if (r) setS("");
  };
  return (
    <>
      <div className="rule">
        <div className="field line-b" style={{ padding: "16px 0" }}>
          <label>
            <span>Shares to redeem</span>
            <span>
              Balance {u ? units(u.shares, SHARE_DECIMALS, 2) : "—"}
              {u && (
                <>
                  {" · "}
                  <button className="linkbtn" onClick={() => setS(formatUnits(u.shares, SHARE_DECIMALS))}>
                    Max
                  </button>
                </>
              )}
            </span>
          </label>
          <div className="row">
            <input className="input input-big" inputMode="decimal" placeholder="0.0" value={ss} onChange={(e) => setS(e.target.value)} aria-label="Shares to redeem" />
            <span className="unit" style={{ alignSelf: "stretch" }}>
              shares
            </span>
          </div>
        </div>
        <span className="xs mute" style={{ display: "block", padding: "8px 0" }}>
          Paid in kind: your slice of the buffer, every sleeve&apos;s idle claims, positions and accrued fees. Never needs the oracle, so it stays open in every phase.
        </span>
      </div>
      <div className="surface stack small" style={{ padding: 16, gap: 8 }}>
        <h6 className="mute">Preview</h6>
        <div className="between">
          <span className="mute">You receive</span>
          <strong>{quote.data ? `${units(quote.data[0], 18, 4)} dWETH + ${units(quote.data[1], 6, 2)} dUSDC` : quote.isFetching ? "quoting…" : "—"}</strong>
        </div>
        <div className="between">
          <span className="mute">Value at mark</span>
          <strong>{quote.data ? `≈ ${usd(valueRaw(quote.data[0], quote.data[1], price), 2)}` : "—"}</strong>
        </div>
        <div className="between">
          <span className="mute">Shares remaining</span>
          <strong>{u && shares >= 0n && !over ? units(u.shares - shares, SHARE_DECIMALS, 2) : "—"}</strong>
        </div>
        {quote.error && <span className="neg">{explain(quote.error)}</span>}
      </div>
      <TxNote t={t} ok="Withdrawn. The tokens are in your wallet." />
      {!w.address ? (
        <WalletButton />
      ) : (
        <button className="btn btn-primary btn-block" disabled={busy || (!w.wrongChain && (!quote.data || over))} onClick={() => (w.wrongChain ? w.switchChain() : submit())}>
          {busy ? "Confirm in wallet…" : w.wrongChain ? "Switch to Unichain Sepolia" : over ? "Not enough shares" : shares <= 0n ? "Enter an amount" : "Withdraw"}
        </button>
      )}
    </>
  );
}

function Mint() {
  const w = useWallet();
  const user = useUser(w.address);
  const m0 = useTx();
  const m1 = useTx();
  const mint = (t: ReturnType<typeof useTx>, token: Address, amount: bigint) => t.run({ address: token, abi: ercAbi, functionName: "mint", args: [w.address, amount] });
  const noGas = user.data && user.data.eth === 0n;
  return (
    <section className="surface stack" style={{ padding: 20, gap: 12 }}>
      <h4>Mint test tokens</h4>
      <p className="small mute">dWETH and dUSDC are free test tokens on Unichain Sepolia. Anyone can mint them; they have no value.</p>
      <div className="row wrapflex" style={{ gap: 8 }}>
        <button className="btn btn-secondary btn-left" style={{ minWidth: 160 }} disabled={!w.address || w.wrongChain || m0.status === "wallet" || m0.status === "confirming"} onClick={() => mint(m0, TOKENS.weth.address, 10n ** 18n)}>
          Mint 1 dWETH
        </button>
        <button className="btn btn-secondary btn-left" style={{ minWidth: 160 }} disabled={!w.address || w.wrongChain || m1.status === "wallet" || m1.status === "confirming"} onClick={() => mint(m1, TOKENS.usdc.address, 2_000n * 10n ** 6n)}>
          Mint 2,000 dUSDC
        </button>
      </div>
      <TxNote t={m0} ok="1 dWETH minted." />
      <TxNote t={m1} ok="2,000 dUSDC minted." />
      <span className="xs mute">
        {noGas ? <strong className="neg">Your wallet has no Unichain Sepolia ETH for gas. </strong> : "Need gas? "}
        <a href="https://docs.unichain.org/docs/tools/faucets" target="_blank" rel="noreferrer">
          Unichain Sepolia faucets ↗
        </a>
      </span>
    </section>
  );
}
