"use client";
import Link from "next/link";
import { useMemo } from "react";
import { ReplayScroll } from "@/components/ReplayScroll";
import { Footer, TestnetBar } from "@/components/AppShell";
import { epochStatus } from "@/components/ui";
import { useNow, useTheme } from "@/components/hooks";
import { usePool } from "@/lib/pool";
import { settlements, useEvents } from "@/lib/events";
import { D, addrUrl, lasnaAddrUrl, txUrl } from "@/lib/deployment";
import { short } from "@/lib/format";

const STEPS = [
  ["01 · Compete", "Curators each run a hook-owned liquidity sleeve inside one Uniswap v4 pool. Same pool, same swaps, same tape."],
  ["02 · Score", "Every 30-minute epoch, each sleeve is marked to Chainlink and scored against holding its own starting tokens."],
  ["03 · Allocate", "A no-regret allocator moves depositor capital toward sleeves that beat holding, as ERC-6909 claims: no token transfers."],
  ["04 · Automate", "A Reactive Network contract settles each epoch on its own. Withdrawals never need the oracle."],
];

export default function Landing() {
  const { data: p } = usePool();
  const ev = useEvents();
  const now = useNow();
  const { theme, cycle } = useTheme();
  const list = useMemo(() => settlements(ev.data, (id) => p?.sleeves[id]?.info.name ?? `#${id}`), [ev.data, p]);
  const last = list[list.length - 1];
  const st = p ? epochStatus(p, now) : null;
  const live = p?.sleeves.filter((s) => s.status === "Live" && !s.isPassive).length;
  const prob = p?.sleeves.filter((s) => s.status === "Probation").length;
  const reactiveCount = list.filter((s) => s.allReactive).length;

  return (
    <div style={{ background: "var(--color-bg)" }}>
      <TestnetBar />
      <nav className="wrap row wrapflex" style={{ padding: "16px 24px", gap: 24 }}>
        <Link href="/" className="brand">
          <span className="brand-mark" />
          Darwin
        </Link>
        <span style={{ flex: 1 }} />
        <a href="#how" className="small plain">How it works</a>
        <a href="#replay" className="small plain">Replay</a>
        <a href="#proof" className="small plain">Proof</a>
        <Link href="/research" className="small plain">Research</Link>
        <button className="btn btn-secondary" onClick={cycle} aria-label="Change theme">
          {theme === "system" ? "Theme: system" : theme === "dark" ? "Theme: dark" : "Theme: light"}
        </button>
        <Link className="btn btn-primary" href="/app">
          Launch app →
        </Link>
      </nav>

      <header className="wrap stack" style={{ padding: "48px 24px 56px", gap: 22 }}>
        <span className="xs mute" style={{ letterSpacing: ".1em", textTransform: "uppercase" }}>
          Uniswap v4 hook · Unichain Sepolia · UHI11 Hookathon
        </span>
        <h1 style={{ maxWidth: "16ch", fontSize: "clamp(40px, 6.4vw, 96px)", lineHeight: 0.95, letterSpacing: "-.035em", textWrap: "balance" }}>
          Curators compete on the same tape. The pool keeps score. <span className="accent">Capital follows proven skill.</span>
        </h1>
        <p className="mute" style={{ fontSize: 18, maxWidth: "60ch", lineHeight: 1.5 }}>
          Liquidity managers usually report their own numbers. In Darwin they share one pool, the hook scores them against the same oracle on every epoch, and the scores decide who manages the capital.
        </p>
        <div className="row wrapflex" style={{ gap: 12 }}>
          <Link className="btn btn-primary btn-left" href="/app" style={{ padding: "13px 16px" }}>
            Launch app →
          </Link>
          <a className="btn btn-secondary btn-left" href="#replay" style={{ padding: "13px 16px" }}>
            Watch 30 days replay ↓
          </a>
        </div>
      </header>

      <section id="how" className="rule">
        <div className="wrap" style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(240px, 1fr))" }}>
          {STEPS.map(([k, t], i) => (
            <div key={k} className="stack" style={{ padding: "24px 20px 28px 0", gap: 8, borderRight: i < 3 ? "1px solid var(--dw-line)" : undefined, paddingLeft: i ? 20 : 0 }}>
              <h6 className={i === 2 ? "accent" : undefined}>{k}</h6>
              <p style={{ fontSize: 15 }}>{t}</p>
            </div>
          ))}
        </div>
      </section>

      <ReplayScroll />

      <section id="proof" className="rule rule-b">
        <div className="wrap" style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(220px, 1fr))" }}>
          <div className="stack" style={{ padding: "22px 20px 22px 0", gap: 4, borderRight: "1px solid var(--dw-line)" }}>
            <h6 className="mute">Live epoch</h6>
            <span style={{ font: "800 40px/1 var(--font-heading)", letterSpacing: "-.03em" }}>{p ? `#${p.state.epochIndex}` : "—"}</span>
            <div className="small mute">{st?.line ?? "reading Unichain Sepolia…"}</div>
          </div>
          <div className="stack" style={{ padding: "22px 20px", gap: 4, borderRight: "1px solid var(--dw-line)" }}>
            <h6 className="mute">Curators</h6>
            <span style={{ font: "800 40px/1 var(--font-heading)", letterSpacing: "-.03em" }}>{p ? (live ?? 0) + (prob ?? 0) : "—"}</span>
            <div className="small mute">{p ? `${live} live · ${prob} on probation · + benchmark` : ""}</div>
          </div>
          <div className="stack" style={{ padding: "22px 20px", gap: 4, borderRight: "1px solid var(--dw-line)" }}>
            <h6 className="mute">Last Reactive settle</h6>
            <span style={{ font: "800 40px/1 var(--font-heading)", letterSpacing: "-.03em" }}>{last ? `#${last.epoch}` : "—"}</span>
            <div className="small mute">
              {last ? (
                <>
                  {last.allClaimsOnly ? "0 token transfers · claims only" : "settled"} ·{" "}
                  <a href={txUrl(last.tx)} target="_blank" rel="noreferrer">
                    tx ↗
                  </a>
                </>
              ) : ev.isLoading ? "loading…" : ""}
            </div>
          </div>
          <div className="stack small" style={{ padding: "22px 0 22px 20px", gap: 8, justifyContent: "center" }}>
            <a href={`${addrUrl(D.hook)}#code`} target="_blank" rel="noreferrer">
              Hook on Uniscan (verified) · {short(D.hook)} ↗
            </a>
            <a href={lasnaAddrUrl(D.rsc)} target="_blank" rel="noreferrer">
              Reactive Lasna · {short(D.rsc)} ↗
            </a>
            <Link href="/app/epochs">All settlements{reactiveCount ? ` (${reactiveCount} by Reactive)` : ""} →</Link>
          </div>
        </div>
      </section>

      <section>
        <div className="wrap">
          {[
            ["Depositors", "Deposit dWETH and dUSDC in any mix, see exactly who manages it, withdraw any time.", "/app/vault"],
            ["Curators", "Register a strategy contract, stake shares, pass probation, compete for capital.", "/app/curate"],
            ["Research", "Read the full replay: method, scoring accuracy, and where Darwin does not win.", "/research"],
          ].map(([k, t, href]) => (
            <Link key={k} href={href} className="plain" style={{ display: "grid", gridTemplateColumns: "minmax(120px, 220px) minmax(0, 1fr) auto", gap: 24, alignItems: "baseline", padding: "28px 0", borderBottom: "2px solid var(--color-divider)" }}>
              <h6>{k}</h6>
              <span style={{ font: "800 clamp(20px, 2.6vw, 34px)/1.15 var(--font-heading)", letterSpacing: "-.02em" }}>{t}</span>
              <span style={{ font: "800 28px var(--font-heading)" }}>→</span>
            </Link>
          ))}
        </div>
      </section>

      <section style={{ background: "var(--color-accent)", color: "#fff" }}>
        <div className="wrap stack" style={{ padding: "72px 24px", gap: 24 }}>
          <h2 style={{ fontSize: "clamp(40px, 6vw, 80px)", lineHeight: 0.95, letterSpacing: "-.035em", maxWidth: "14ch" }}>Watch the next epoch settle.</h2>
          <Link className="btn" href="/app" style={{ alignSelf: "flex-start", background: "var(--color-bg)", color: "var(--color-text)", borderColor: "var(--color-bg)", minWidth: 220, justifyContent: "flex-start", padding: "14px 18px", fontSize: 15 }}>
            Launch app →
          </Link>
        </div>
      </section>
      <Footer />
    </div>
  );
}
