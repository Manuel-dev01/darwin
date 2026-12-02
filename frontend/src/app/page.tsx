"use client";
import Link from "next/link";
import { useMemo, useRef, useState } from "react";
import { Footer, TestnetBar } from "@/components/AppShell";
import { CHAPTERS, TOWERS, TowerStage, type LiveTower } from "@/components/TowerStage";
import { epochStatus } from "@/components/ui";
import { useNow, useTheme } from "@/components/hooks";
import { usePool, type Snapshot } from "@/lib/pool";
import { settlements, useEvents } from "@/lib/events";
import { D, addrUrl, lasnaAddrUrl, txUrl } from "@/lib/deployment";
import { pct, short } from "@/lib/format";

const NAMES = ["Hero", "The problem", "Sleeves", "Scoring", "Capital follows skill", "Probation", "Proof"];
const HINTS = [
  "move your mouse · scroll",
  "separate pools, separate baselines",
  "one pool · one tape",
  "red plane = holding",
  "claims, not transfers",
  "dashed = paper-trading",
  "front view = live leaderboard",
];

type Live = { epochMin: number; probEpochs: number; agent: "Probation" | "Live" | "Retired" | "None" | undefined };

const chapters = (l: Live) => [
  {
    id: "ch-1",
    n: "—",
    t: "Curation runs on screenshots.",
    b: "Today every curator trades in a different pool, over a different window, against a different baseline. Their track records can’t be compared, and nothing takes capital away when they lose it.",
    k: "Four curators, four towers, no common ground.",
  },
  {
    id: "ch-2",
    n: "01",
    t: "Sleeves on the same tape",
    b: "Darwin puts every curator inside one Uniswap v4 pool. Each runs a sleeve of the depositors’ capital, and every sleeve trades against the same swaps.",
    k: "The red line is the tape: one price path for everyone.",
  },
  {
    id: "ch-3",
    n: "02",
    t: "Scored against holding",
    b: "Every epoch, each sleeve is marked to a Chainlink price and compared with simply holding its starting tokens. Above the plane is alpha; below it is a loss.",
    k: `${l.epochMin}-minute epochs on testnet. Settlement triggered by Reactive Network.`,
  },
  {
    id: "ch-4",
    n: "03",
    t: "Capital follows skill",
    b: "The allocator moves weight toward curators that beat holding and away from those that trail it. A passive full-range benchmark always keeps a share, and a small floor lets any sleeve earn its way back.",
    k: "Capital moves as internal ERC-6909 claims: zero token transfers.",
  },
  {
    id: "ch-5",
    n: "04",
    t: "Probation for newcomers",
    b:
      l.agent === "Live"
        ? `Signed Range Agent, an off-chain agent that signs its ranges with EIP-712, paper-traded on a dust position until it beat the passive benchmark over ${l.probEpochs} epochs, after a 20% haircut. It now runs real capital.`
        : `Signed Range Agent, an off-chain agent that signs its ranges with EIP-712, paper-trades on a dust position. It has to beat the passive benchmark over ${l.probEpochs} epochs, after a 20% haircut, before it gets real capital.`,
    k: "Fees only on excess return, vested over 24 epochs, clawed back on later losses.",
  },
];

const ROLES = [
  ["Depositors", "Deposit dWETH and dUSDC in any mix, see who manages it, withdraw in kind any time.", "/app/vault"],
  ["Curators", "Register a strategy, stake, pass probation, compete for capital.", "/app/curate"],
  ["Research", "30-day replay on real ETH prices: accurate scoring, and no return claims.", "/research"],
] as const;

/** Final chapter: towers rearranged into the live ranking, height from the live weight. */
function liveTowers(p: Snapshot | undefined): (LiveTower | null)[] | null {
  if (!p) return null;
  const slot = (name: string) => p.sleeves.find((s) => s.info.name === name && (s.status === "Live" || s.status === "Probation"));
  const found = TOWERS.map(slot);
  if (!found.some(Boolean)) return null;
  const live = found
    .map((s, j) => ({ s, j }))
    .filter((e) => e.s?.status === "Live")
    .sort((a, b) => b.s!.weight - a.s!.weight);
  const xs = [-3, -1.5, 0, 1.5, 3];
  const out: (LiveTower | null)[] = TOWERS.map(() => null);
  live.forEach(({ s, j }, rank) => {
    out[j] = { label: `${s!.info.name} · ${pct(s!.weight, 1)}`, height: Math.min(6.5, 0.8 + s!.weight * 12), x: xs[rank] };
  });
  const prob = found[4];
  if (prob?.status === "Probation") out[4] = { label: `${prob.info.name} · probation`, height: 1.2, x: xs[Math.min(4, live.length)], probation: true };
  return out.map((t) => t ?? { hidden: true, label: "", height: 0.01, x: 0 });
}

export default function Landing() {
  const { data: p, error: poolError, refetch } = usePool();
  const ev = useEvents();
  const now = useNow();
  const { theme, cycle } = useTheme();
  const wrap = useRef<HTMLDivElement>(null);
  const [ch, setCh] = useState(0);

  const list = useMemo(() => settlements(ev.data, (id) => p?.sleeves[id]?.info.name ?? `#${id}`), [ev.data, p]);
  const last = list[list.length - 1];
  const st = p ? epochStatus(p, now) : null;
  const live = p?.sleeves.filter((s) => s.status === "Live" && !s.isPassive).length ?? 0;
  const prob = p?.sleeves.filter((s) => s.status === "Probation").length ?? 0;
  const towers = useMemo(() => liveTowers(p), [p]);
  const CH = chapters({ epochMin: (p?.config.epochLength ?? 1800) / 60, probEpochs: p?.config.probationEpochs ?? 6, agent: p?.sleeves.find((s) => s.info.name === "Signed Range Agent")?.status });

  return (
    <div style={{ background: "var(--color-bg)" }}>
      <TestnetBar />
      <nav className="wrap row wrapflex land-nav">
        <Link href="/" className="brand">
          <span className="brand-mark" />
          Darwin
        </Link>
        <span style={{ flex: 1 }} />
        <a href="#ch-1" className="small plain hide-sm">The problem</a>
        <a href="#ch-2" className="small plain hide-sm">How it works</a>
        <a href="#ch-6" className="small plain hide-sm">Proof</a>
        <Link href="/research" className="small plain">Research</Link>
        <button className="btn btn-secondary hide-sm" onClick={cycle} aria-label="Change theme">
          {theme === "system" ? "Theme: system" : theme === "dark" ? "Theme: dark" : "Theme: light"}
        </button>
        <Link className="btn btn-primary" href="/app">
          Launch app →
        </Link>
      </nav>

      <div ref={wrap} style={{ position: "relative" }}>
        <div className="stage-wrap">
          <TowerStage wrap={wrap} live={towers} onChapter={setCh} />
        </div>

        <section id="ch-0" className="chapter hero-ch">
          <div className="wrap stack chapter-in" style={{ gap: 24 }}>
            <span className="xs mute" style={{ letterSpacing: ".1em", textTransform: "uppercase" }}>
              Uniswap v4 hook · UHI11 Hookathon
            </span>
            <h1 className="hero-h">
              Curators compete on the same tape. The pool keeps score. <span className="accent">Capital follows proven skill.</span>
            </h1>
            <p style={{ maxWidth: "44ch", fontSize: 18, lineHeight: 1.5, textWrap: "pretty" }}>
              Each tower is a curator’s sleeve of depositor capital, all in one Uniswap pool. Scroll to watch an epoch play out.
            </p>
            <div className="row wrapflex" style={{ gap: 12 }}>
              <Link className="btn btn-primary btn-left hero-btn" href="/app">
                Launch app →
              </Link>
              <a className="btn btn-secondary btn-left hero-btn" href="#ch-6" style={{ background: "var(--color-bg)" }}>
                Skip to proof ↓
              </a>
            </div>
          </div>
        </section>

        {CH.map((c) => (
          <section key={c.id} id={c.id} className="chapter">
            <div className="wrap chapter-in">
              <div className="card-ch stack" style={{ maxWidth: 460, gap: 12 }}>
                <span style={{ font: "800 56px/1 var(--font-heading)", letterSpacing: "-.04em", color: "var(--color-accent)" }}>{c.n}</span>
                <h2 style={{ fontSize: 36, lineHeight: 1.02, letterSpacing: "-.025em" }}>{c.t}</h2>
                <p style={{ fontSize: 16, lineHeight: 1.55, textWrap: "pretty" }}>{c.b}</p>
                <span className="small mute" style={{ borderTop: "1px solid var(--dw-line)", paddingTop: 10 }}>
                  {c.k}
                </span>
              </div>
            </div>
          </section>
        ))}

        <section id="ch-6" className="chapter" style={{ alignItems: "flex-start" }}>
          <div className="wrap chapter-in" style={{ paddingTop: 72 }}>
            <div className="card-ch stack" style={{ maxWidth: 560, gap: 14 }}>
              <h6 className="mute">Live on Unichain Sepolia</h6>
              <h2 style={{ fontSize: 40, lineHeight: 1, letterSpacing: "-.03em" }}>The pool keeps score.</h2>
              <div className="proof3">
                <div>
                  <h6 className="mute">Epoch</h6>
                  <span className="big">{p ? `#${p.state.epochIndex}` : "—"}</span>
                  <div className="xs mute">
                    {st ? (
                      st.line
                    ) : poolError ? (
                      <>
                        Couldn&apos;t reach Unichain Sepolia ·{" "}
                        <button className="linkbtn" onClick={() => refetch()}>
                          retry
                        </button>
                      </>
                    ) : (
                      "reading Unichain Sepolia…"
                    )}
                  </div>
                </div>
                <div>
                  <h6 className="mute">Curators</h6>
                  <span className="big">{p ? live + prob : "—"}</span>
                  <div className="xs mute">{p ? `${live} live · ${prob} on probation · + benchmark` : ""}</div>
                </div>
                <div>
                  <h6 className="mute">Last settle</h6>
                  <span className="big">{last ? `#${last.epoch}` : "—"}</span>
                  <div className="xs mute">
                    {last ? (
                      <>
                        {last.allReactive ? "by Reactive · " : ""}
                        {last.allClaimsOnly ? "0 token transfers · " : ""}
                        <a href={txUrl(last.tx)} target="_blank" rel="noreferrer">
                          tx ↗
                        </a>
                      </>
                    ) : ev.isLoading ? (
                      "loading…"
                    ) : ev.error ? (
                      "history unavailable"
                    ) : (
                      ""
                    )}
                  </div>
                </div>
              </div>
              {towers && (
                <p className="small mute hide-sm">
                  The towers behind this card are the live allocation, ranked left to right by weight.
                </p>
              )}
              <div className="stack small" style={{ gap: 6 }}>
                <a href={`${addrUrl(D.hook)}#code`} target="_blank" rel="noreferrer">
                  Hook on Uniscan (verified) · {short(D.hook)} ↗
                </a>
                <a href={lasnaAddrUrl(D.rsc)} target="_blank" rel="noreferrer">
                  Reactive Lasna RSC · {short(D.rsc)} ↗
                </a>
                <Link href="/app/epochs">Every settlement, with its callbacks →</Link>
              </div>
              <Link className="btn btn-primary btn-block" href="/app/leaderboard" style={{ padding: "14px 16px", fontSize: 15 }}>
                Open the live leaderboard →
              </Link>
            </div>
          </div>
        </section>
        {/* above the scrolling cards (z-index 2), pinned to the bottom of the viewport while the chapters scroll */}
        <div className="stage-progress" aria-hidden="true">
          <div className="between xs" style={{ letterSpacing: ".08em", textTransform: "uppercase" }}>
            <span>
              <strong>{String(ch + 1).padStart(2, "0")}</strong> / {String(CHAPTERS).padStart(2, "0")} · {NAMES[ch]}
            </span>
            <span className="mute">{HINTS[ch]}</span>
          </div>
          <div style={{ display: "grid", gridTemplateColumns: `repeat(${CHAPTERS},1fr)`, gap: 3 }}>
            {NAMES.map((n, i) => (
              <div key={n} style={{ height: 3, background: i <= ch ? "var(--color-text)" : "var(--color-neutral-300)" }} />
            ))}
          </div>
        </div>
      </div>

      <section className="rule" style={{ position: "relative", zIndex: 1, background: "var(--color-bg)" }}>
        <div className="wrap">
          {ROLES.map(([k, t, href]) => (
            <Link key={k} href={href} className="plain role-row">
              <h6>{k}</h6>
              <span style={{ font: "800 clamp(20px, 2.6vw, 34px)/1.15 var(--font-heading)", letterSpacing: "-.02em" }}>{t}</span>
              <span style={{ font: "800 28px var(--font-heading)" }}>→</span>
            </Link>
          ))}
        </div>
      </section>

      <section style={{ position: "relative", zIndex: 1, background: "var(--color-accent)", color: "#fff" }}>
        <div className="wrap stack" style={{ padding: "72px 24px", gap: 24 }}>
          <h2 style={{ fontSize: "clamp(40px, 6vw, 80px)", lineHeight: 0.95, letterSpacing: "-.035em", maxWidth: "14ch" }}>Watch the next epoch settle.</h2>
          <Link className="btn" href="/app" style={{ alignSelf: "flex-start", background: "var(--color-bg)", color: "var(--color-text)", borderColor: "var(--color-bg)", minWidth: 220, justifyContent: "flex-start", padding: "14px 18px", fontSize: 15 }}>
            Launch app →
          </Link>
        </div>
      </section>
      <div style={{ position: "relative", zIndex: 1, background: "var(--color-bg)" }}>
        <Footer />
      </div>
    </div>
  );
}
