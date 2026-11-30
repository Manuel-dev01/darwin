"use client";
import Link from "next/link";
import { useMemo } from "react";
import replay from "@/data/replay.json";
import { Footer, TestnetBar } from "@/components/AppShell";
import { REPLAY_NAMES, ReplayScroll } from "@/components/ReplayScroll";

const RESULTS = "https://github.com/Manuel-dev01/darwin/blob/main/test/sim/RESULTS.md";
const FILLS = ["var(--color-neutral-400)", "var(--color-text)", "var(--color-neutral-700)", "var(--color-neutral-500)", "var(--color-accent)"];

function Table({ head, rows, bold }: { head: string[]; rows: (string | number)[][]; bold?: (r: number, c: number) => boolean }) {
  return (
    <div className="table-scroll">
      <table style={{ width: "100%", borderCollapse: "collapse", fontSize: 14, minWidth: 520 }}>
        <thead>
          <tr>
            {head.map((h) => (
              <th key={h} className="th" style={{ padding: "8px 12px 8px 0", borderBottom: "2px solid var(--color-divider)" }}>
                {h}
              </th>
            ))}
          </tr>
        </thead>
        <tbody>
          {rows.map((r, i) => (
            <tr key={i}>
              {r.map((c, k) => (
                <td key={k} style={{ padding: "9px 12px 9px 0", borderBottom: "1px solid var(--dw-line)", fontWeight: bold?.(i, k) ? 700 : 400 }}>
                  {c}
                </td>
              ))}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

function Head({ n, t, sub }: { n: number; t: string; sub: string }) {
  return (
    <div className="section-head">
      <h3>
        {n} · {t}
      </h3>
      <span className="xs mute">{sub}</span>
    </div>
  );
}

export default function Research() {
  const areas = useMemo(() => {
    const W = 600, H = 240, n = replay.epochs, step = 4;
    const idx = Array.from({ length: Math.ceil(n / step) }, (_, i) => Math.min(n - 1, i * step));
    return FILLS.map((fill, k) => {
      const top: string[] = [], bot: string[] = [];
      for (const i of idx) {
        const tot = replay.weightBps.reduce((a, s) => a + s[i], 0) || 1;
        const below = replay.weightBps.slice(0, k).reduce((a, s) => a + s[i], 0) / tot;
        const mine = replay.weightBps[k][i] / tot;
        const x = ((i / (n - 1)) * W).toFixed(1);
        bot.push(`${x},${(H - below * H).toFixed(1)}`);
        top.push(`${x},${(H - (below + mine) * H).toFixed(1)}`);
      }
      return { fill, d: `M${top.join("L")}L${bot.reverse().join("L")}Z` };
    });
  }, []);
  const last = replay.epochs - 1;

  return (
    <div style={{ minHeight: "100vh" }}>
      <TestnetBar />
      <nav className="wrap row wrapflex" style={{ padding: "16px 24px", gap: 24, maxWidth: 1200 }}>
        <Link href="/" className="brand">
          <span className="brand-mark" />
          Darwin
        </Link>
        <span style={{ flex: 1 }} />
        <Link href="/" className="small plain">Home</Link>
        <span className="small" aria-current="page">Research</span>
        <Link className="btn btn-primary" href="/app">
          Launch app →
        </Link>
      </nav>
      <main className="wrap stack" style={{ maxWidth: 1200, padding: "48px 24px 96px", gap: 56 }}>
        <header className="stack" style={{ gap: 16, maxWidth: 820 }}>
          <h6 className="mute">Research · replay</h6>
          <h1 style={{ fontSize: "clamp(36px, 5vw, 56px)", lineHeight: 1 }}>30 days of real ETH prices, replayed through Darwin</h1>
          <p className="mute" style={{ fontSize: 18, lineHeight: 1.55 }}>
            Real 5-minute ETH/USD closes (Coinbase, checked against 149 Chainlink rounds: median gap 0.06%) run through the real hook and PoolManager with one-hour epochs, the same strategy contracts that run on testnet, and a rational arbitrageur. The assumptions were fixed before the first run.
          </p>
        </header>

        <section className="rule rule-b" style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(min(100%, 300px), 1fr))" }}>
          <div style={{ padding: "22px 24px 22px 0" }}>
            <h6 style={{ marginBottom: 8 }}>What this shows</h6>
            <p style={{ fontSize: 15 }}>Epoch scores track the vault&apos;s true trading result closely, and the allocator takes capital from a curator that keeps losing to holding, on data the settings were never tuned on.</p>
          </div>
          <div style={{ padding: "22px 24px" }}>
            <h6 className="accent" style={{ marginBottom: 8 }}>What this does not show</h6>
            <p style={{ fontSize: 15 }}>That depositors earn more than a simple split. On unseen windows, equal weights beat Darwin in 11 of 12 runs. We make no return claims.</p>
          </div>
          <div style={{ padding: "22px 0 22px 24px" }}>
            <h6 style={{ marginBottom: 8 }}>Method</h6>
            <p style={{ fontSize: 15 }}>
              Three 30-day windows (ETH −28%, −7%, +8%). Tuned on the first 20 days of the first; the others were fetched afterwards and run once with settings frozen. <a href={RESULTS} target="_blank" rel="noreferrer">Full results &amp; data ↗</a>
            </p>
          </div>
        </section>

        <div style={{ margin: "0 -24px" }}>
          <ReplayScroll />
        </div>

        <section className="stack" style={{ gap: 14 }}>
          <Head n={1} t="Capital share over time" sub="unseen window, Sep 20 – Oct 20 2026 · share of allocated capital by sleeve" />
          <svg viewBox="0 0 600 240" preserveAspectRatio="none" style={{ width: "100%", height: 300, display: "block" }} role="img" aria-label="Stacked share of capital per sleeve over 30 days">
            {areas.map((a, i) => (
              <path key={i} d={a.d} fill={a.fill} stroke="var(--color-bg)" strokeWidth={1} vectorEffect="non-scaling-stroke" />
            ))}
          </svg>
          <div className="between xs mute">
            <span>Day 0</span>
            <span>Day 10</span>
            <span>Day 20</span>
            <span>Day 30</span>
          </div>
          <div className="row wrapflex xs" style={{ gap: "6px 18px" }}>
            {REPLAY_NAMES.map((n, i) => (
              <span key={n} className="row" style={{ gap: 6 }}>
                <span className="swatch" style={{ background: FILLS[i] }} />
                {n} {(replay.weightBps[i][last] / 100).toFixed(1)}%
              </span>
            ))}
          </div>
          <p style={{ fontSize: 15, maxWidth: "72ch" }}>
            Tight Bleeder sits in the narrowest range the guardrails allow and chases every move. It starts with an equal share, drops under 10% within a day, bottoms at 3.2% near day 10, wins weight back during a calm stretch (up to 30% on day 16: its tight range earns real fees there), and ends at 2.2%. Its share swings with its luck: 10.9% on average over the month, above 10% in 299 of 719 epochs. Every curator trailed holding in this month; capital went to the ones that lost least. Eta 3, reward scale 100 bps, floor 0.5%, noise volume 10% of the vault per day.
          </p>
        </section>

        <section className="stack" style={{ gap: 14 }}>
          <Head n={2} t="Scoring accuracy" sub="summed epoch scores vs. the vault's true markout at the reference price, bps over 30 days" />
          <Table head={["Run (training window)", "Summed scores", "True markout"]} rows={[["Darwin", "+458", "+483"], ["Equal weights", "+503", "+516"], ["Passive only", "+700", "+697"]]} />
          <p style={{ fontSize: 15, maxWidth: "72ch" }}>Within 25 bps in every run. On the holdout windows the scores run 10 to 35 bps below the true markout: conservative, not flattering.</p>
        </section>

        <section className="stack" style={{ gap: 14 }}>
          <Head n={3} t="Starving a losing curator" sub="Tight Bleeder's final share of capital" />
          <Table
            head={["Window", "Noise", "Before tuning", "Live settings"]}
            rows={[
              ["Training, ETH −28%", "10%", "19.2%", "10.2%"],
              ["Training", "50%", "17.2%", "7.1%"],
              ["Unseen, ETH −7%", "10%", "20.2%", "2.2%"],
              ["Unseen, ETH −7%", "50%", "17.7%", "2.9%"],
              ["Unseen, ETH +8%", "10%", "17.5%", "7.7%"],
              ["Unseen, ETH +8%", "50%", "23.8%", "20.7%"],
            ]}
            bold={(_, c) => c === 3}
          />
          <p style={{ fontSize: 15, maxWidth: "72ch" }}>
            The old settings (5% floor mixed in every hour, rewards clipped at 10 bps) forgot a loser in about 20 epochs. The live settings starve it better in every window tested, but miss the 10% target at high noise in the rising month.
          </p>
        </section>

        <section className="stack" style={{ gap: 14 }}>
          <Head n={4} t="Depositor outcome" sub="vault against HODL over 30 days, bps (unseen ETH −7% window)" />
          <Table
            head={["Seed", "Noise", "Equal weights", "Before tuning", "Live settings"]}
            rows={[
              [1, "10%", "230", "186", "190"],
              [2, "10%", "200", "184", "182"],
              [1, "50%", "648", "601", "574"],
              [2, "50%", "625", "588", "532"],
            ]}
            bold={(_, c) => c === 2}
          />
          <p style={{ fontSize: 15, maxWidth: "72ch" }}>
            Equal weights did better in every row. Concentrating capital in the best curator dilutes that curator&apos;s fee income, and the gain from picking it is lost. Reallocation never swaps, so in a falling market the vault drifts into ETH (about 80% ETH on average in the −28% month) in a way per-epoch scores cannot see.
          </p>
        </section>

        <section className="stack" style={{ gap: 14 }}>
          <Head n={5} t="A fix that failed its own test" sub="remainder range for idle leftovers, ships off" />
          <p style={{ fontSize: 15, maxWidth: "72ch" }}>
            We built a fix for the drift (leftover tokens go into a one-sided range next to the price) and wrote the pass rule down before running it on a fresh window: improve against HODL in 3 of 4 runs and keep the bleeder under 10%. It improved 2 of 4 and did not keep the bleeder under 10%, so it ships disabled. It cut ETH drift in the falling month (worth about 400 bps there) but sold into every rebound elsewhere.
          </p>
        </section>

        <section className="surface stack" style={{ padding: 24, gap: 10 }}>
          <h4>Limitations</h4>
          {[
            "Noise flow is synthetic (Poisson arrivals, lognormal sizes) and fixed in size whatever the pool depth, which favours thin liquidity.",
            "Three 30-day windows, one pair. Trending and ranging regimes may behave differently.",
            "Four strategies plus a deliberate loser. Curators with correlated strategies are harder to separate.",
            "No gas or Reactive callback costs in sleeve returns. One deposit at the start, no later flows.",
          ].map((l) => (
            <div key={l} className="row small" style={{ gap: 12, borderTop: "1px solid var(--dw-line)", paddingTop: 8, alignItems: "flex-start" }}>
              <strong className="accent">—</strong>
              {l}
            </div>
          ))}
          <span className="xs mute">
            Reproduce the chart and scroll (holdout window): <code>REPLAY=true RECORD=true NOISE_BPS=1000 CSV=test/sim/data/ethusd_5m_holdout.csv FOUNDRY_PROFILE=sim forge test --match-path test/sim/Replay.t.sol --match-test test_bleederIsStarved -vv</code>. Every table: <code>REPLAY=true FOUNDRY_PROFILE=sim forge test --match-path test/sim/Replay.t.sol -vv</code>
          </span>
        </section>
      </main>
      <Footer />
    </div>
  );
}
