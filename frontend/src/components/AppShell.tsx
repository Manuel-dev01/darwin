"use client";
import Link from "next/link";
import { usePathname } from "next/navigation";
import { useEffect, type ReactNode } from "react";
import { usePool } from "@/lib/pool";
import { useWallet } from "@/lib/wallet";
import { ago, short } from "@/lib/format";
import { useNow, useTheme } from "./hooks";
import { gateBps, offOracle } from "./ui";

const NAV = [
  ["/app", "Overview"],
  ["/app/leaderboard", "Leaderboard"],
  ["/app/epochs", "Epochs"],
  ["/app/vault", "Deposit / Withdraw"],
  ["/app/curate", "Become a curator"],
  ["/research", "Research"],
] as const;

export function TestnetBar() {
  return (
    <div className="topbar">
      <strong style={{ letterSpacing: ".08em" }}>TESTNET</strong>
      <span>Live on Unichain Sepolia · test tokens only, no real value</span>
    </div>
  );
}

export function WalletButton() {
  const w = useWallet();
  if (!w.ready) return <button className="btn btn-primary" disabled>Connect wallet</button>;
  if (!w.hasProvider)
    return (
      <a className="btn btn-secondary" href="https://metamask.io/download/" target="_blank" rel="noreferrer">
        Install a wallet ↗
      </a>
    );
  if (!w.address)
    return (
      <button className="btn btn-primary" onClick={() => w.connect()} disabled={w.connecting}>
        {w.connecting ? "Connecting…" : "Connect wallet"}
      </button>
    );
  if (w.wrongChain)
    return (
      <button className="btn btn-primary" onClick={() => w.switchChain()}>
        Switch to Unichain Sepolia
      </button>
    );
  return (
    <button className="btn btn-secondary" onClick={() => w.disconnect()} title="Disconnect">
      {short(w.address)}
    </button>
  );
}

function Banners() {
  const { data: p, error, refetch, dataUpdatedAt } = usePool();
  const now = useNow();
  const out: ReactNode[] = [];
  if (error)
    out.push(
      <div key="err" className="banner banner-err">
        <div className="wrap banner-in">
          <strong>RPC error</strong>
          <span style={{ flex: 1, minWidth: 240 }}>
            Can&apos;t read pool state from Unichain Sepolia.{p ? ` Showing values from block ${p.block.toLocaleString("en-US")}.` : ""}
          </span>
          <button className="btn" onClick={() => refetch()}>Retry</button>
        </div>
      </div>,
    );
  if (p && !p.oracleFresh)
    out.push(
      <div key="stale" className="banner">
        <div className="wrap banner-in">
          <span className="tag tag-accent">DEPOSITS PAUSED</span>
          <span style={{ flex: 1, minWidth: 240 }}>
            Chainlink ETH/USD is stale{p.answers && now ? ` (last update ${ago(now - p.answers.ethUpdatedAt)})` : ""}. Settlement waits for a fresh price. <strong>Withdrawals stay open.</strong>
          </span>
          <Link className="btn btn-secondary" href="/app/vault?tab=withdraw">Withdraw →</Link>
        </div>
      </div>,
    );
  if (p && p.oracleFresh && p.oraclePrice && offOracle(p)) {
    const g = gateBps(p);
    const lim = p.config.maxOracleDevBps;
    const spotOk = (g.spot ?? 0) <= lim;
    out.push(
      <div key="dev" className="banner">
        <div className="wrap banner-in">
          <span className="tag tag-accent">PRICE GATE</span>
          <span style={{ flex: 1, minWidth: 240 }}>
            {spotOk
              ? `The pool is back within range of Chainlink, but its 5-minute average is still ${Math.round(g.twap ?? 0)} bps away (limit ${lim}). Deposits and settlement reopen within a few minutes as the average catches up.`
              : `The pool price is ${Math.round(g.spot ?? 0)} bps from Chainlink (limit ${lim}). Deposits and settlement wait until an arbitrage swap closes the gap.`}{" "}
            <strong>Withdrawals stay open.</strong>
          </span>
        </div>
      </div>,
    );
  }
  void dataUpdatedAt;
  return <>{out}</>;
}

function WalletError() {
  const w = useWallet();
  if (!w.error) return null;
  return (
    <div className="banner" role="alert">
      <div className="wrap banner-in">
        <span className="tag tag-accent">WALLET</span>
        <span style={{ flex: 1, minWidth: 240 }}>{w.error}</span>
        <button className="btn btn-secondary" onClick={() => w.clearError()}>Dismiss</button>
      </div>
    </div>
  );
}

function ChainGuard() {
  const w = useWallet();
  if (!w.wrongChain) return null;
  return (
    <div className="banner">
      <div className="wrap banner-in">
        <span className="tag tag-accent">WRONG NETWORK</span>
        <span style={{ flex: 1, minWidth: 240 }}>Your wallet is on chain {w.chainId}. Darwin runs on Unichain Sepolia (1301).</span>
        <button className="btn btn-primary" onClick={() => w.switchChain()}>Switch network</button>
      </div>
    </div>
  );
}

export function AppShell({ children }: { children: ReactNode }) {
  const path = usePathname();
  const { theme, cycle } = useTheme();
  const active = (href: string) => (href === "/app" ? path === "/app" : path === href || path.startsWith(href + "/"));
  // M7: on phones the tab strip scrolls; keep the current tab in view
  useEffect(() => {
    document.querySelector('.tab[aria-current="page"]')?.scrollIntoView({ inline: "center", block: "nearest" });
  }, [path]);
  return (
    <div style={{ minHeight: "100vh", display: "flex", flexDirection: "column" }}>
      <TestnetBar />
      <header className="apphead">
        <div className="wrap apphead-in">
          <Link href="/" className="brand">
            <span className="brand-mark" />
            Darwin
          </Link>
          <nav className="tabs" aria-label="App">
            {NAV.map(([href, label]) => (
              <Link key={href} href={href} className="tab" aria-current={active(href) ? "page" : undefined}>
                {label}
              </Link>
            ))}
          </nav>
          <div className="row head-actions" style={{ gap: 8, padding: "10px 0" }}>
            <span className="chip hide-sm">
              <span className="chip-dot" />
              Unichain Sepolia
            </span>
            <button className="btn btn-secondary" onClick={cycle} aria-label="Change theme">
              <span className="hide-sm">Theme: </span>
              {theme}
            </button>
            <WalletButton />
          </div>
        </div>
      </header>
      <ChainGuard />
      <WalletError />
      <Banners />
      <main className="wrap main" style={{ flex: 1 }}>{children}</main>
      <Footer />
    </div>
  );
}

export function Footer() {
  return (
    <footer className="foot">
      <div className="wrap foot-in">
        <span>Darwin · Uniswap v4 hook · Unichain Sepolia · test tokens only</span>
        <span className="row" style={{ gap: 20 }}>
          <a href="https://sepolia.uniscan.xyz/address/0x9797C655b26F5Fe344F7119342bcABb6B89c38C0#code" target="_blank" rel="noreferrer">Contracts</a>
          <a href="https://github.com/Manuel-dev01/darwin" target="_blank" rel="noreferrer">GitHub</a>
          <Link href="/research">Research</Link>
        </span>
      </div>
    </footer>
  );
}
