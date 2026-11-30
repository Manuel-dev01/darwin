"use client";
import Link from "next/link";
import { useMemo } from "react";
import { usePool, ranked, type Snapshot } from "@/lib/pool";
import { settlements, useEvents, type Settlement } from "@/lib/events";
import { useWallet } from "@/lib/wallet";
import { useUser } from "@/lib/user";
import { D, POOL_ID, addrUrl, lasnaAddrUrl, txUrl } from "@/lib/deployment";
import { ago, num, pct, short, spct, spp, units, usd, utc } from "@/lib/format";
import { deviationBps, valueForShares, valueRaw } from "@/lib/math";
import { Kpi, SkelKpis, StatusTag, Tx, epochStatus, sleeveFill } from "@/components/ui";
import { useNow } from "@/components/hooks";

export default function Overview() {
  const { data: p, isLoading } = usePool();
  const ev = useEvents();
  const list = useMemo(() => settlements(ev.data, (id) => p?.sleeves[id]?.info.name ?? `#${id}`), [ev.data, p]);
  const now = useNow();

  return (
    <>
      <div className="between" style={{ alignItems: "flex-end" }}>
        <div className="stack" style={{ gap: 6 }}>
          <h1>Pool overview</h1>
          <div className="small mute">
            dWETH / dUSDC · hook{" "}
            <a href={addrUrl(D.hook)} target="_blank" rel="noreferrer">
              {short(D.hook)}
            </a>{" "}
            · pool {short(POOL_ID, 6)}
          </div>
        </div>
        <Link className="btn btn-primary" href="/app/vault">
          Deposit / Withdraw
        </Link>
      </div>
      {isLoading || !p ? <SkelKpis /> : <Body p={p} list={list} now={now} evLoading={ev.isLoading} evError={!!ev.error} />}
    </>
  );
}

function Body({ p, list, now, evLoading, evError }: { p: Snapshot; list: Settlement[]; now: number; evLoading: boolean; evError: boolean }) {
  const st = epochStatus(p, now);
  const w = useWallet();
  const user = useUser(w.address);
  const last = list[list.length - 1];
  const price = p.oraclePrice ?? p.poolPrice;
  const nav = Number(p.nav);
  const buffer = valueRaw(p.state.buffer0, p.state.buffer1, price);
  const sharePrice = p.state.totalShares > 0n ? Number(valueForShares(10n ** 12n, p.state.totalShares, p.nav)) / 1e6 : 1;
  const dev = p.oraclePrice ? deviationBps(p.poolPrice, p.oraclePrice) : null;
  const rows = ranked(p.sleeves);
  const live = rows.filter((s) => s.status === "Live" && !s.isPassive);
  const probation = rows.filter((s) => s.status === "Probation");
  const cells = list.slice(-23);
  const tot0 = p.state.buffer0 + p.sleeves.reduce((a, s) => a + s.amount0, 0n);
  const tot1 = p.state.buffer1 + p.sleeves.reduce((a, s) => a + s.amount1, 0n);

  const alloc = [...p.sleeves]
    .filter((s) => s.value > 0n && s.status !== "None")
    .sort((a, b) => Number(b.value - a.value))
    .map((s) => ({ key: String(s.id), name: s.info.name, share: Number(s.value) / nav, d: last?.deltas?.[s.id] as number | undefined, fill: sleeveFill(s) }));
  if (buffer / nav > 0.0005)
    alloc.push({ key: "buf", name: "Unallocated buffer", share: buffer / nav, d: undefined, fill: "repeating-linear-gradient(45deg, var(--color-divider) 0 2px, transparent 2px 6px)" });

  const myValue = user.data ? valueForShares(user.data.shares, p.state.totalShares, p.nav) : 0n;
  const maxD = last?.deltas ? Math.max(...Object.values(last.deltas).map(Math.abs), 0.01) : 1; // bars on a >= 1 pp scale

  return (
    <>
      <section className="two" style={{ gap: 0, borderTop: "2px solid var(--color-divider)", borderBottom: "2px solid var(--color-divider)" }}>
        <div className="stack" style={{ padding: "22px 24px 22px 0", gap: 14 }}>
          <div className="between">
            <h6>Current epoch</h6>
            <span className={`tag ${st.tone === "accent" ? "tag-accent" : "tag-bench"}`}>{st.tag}</span>
          </div>
          <div className="row wrapflex" style={{ gap: 18, alignItems: "baseline" }}>
            <span className="huge">#{p.state.epochIndex}</span>
            <span className="mute" style={{ fontSize: 15 }}>
              {st.line}
            </span>
          </div>
          <div style={{ height: 4, background: "var(--dw-tint)" }}>
            <div style={{ height: 4, width: `${st.progress}%`, background: st.tone === "accent" ? "var(--color-accent)" : "var(--color-text)" }} />
          </div>
          <span className="xs mute">
            {p.config.epochLength / 60}-minute epochs · settled by a{" "}
            <a href={lasnaAddrUrl(D.rsc)} target="_blank" rel="noreferrer">
              Reactive Network contract
            </a>{" "}
            once a swap marks the epoch due
          </span>
        </div>
        <div className="stack" style={{ padding: "22px 0 22px 0", gap: 12 }}>
          <div className="between">
            <h6>Settled epochs</h6>
            <Link href="/app/epochs" className="small">
              Epoch feed →
            </Link>
          </div>
          {evLoading ? (
            <div className="skel" style={{ height: 36 }} />
          ) : evError ? (
            <span className="small mute">Settlement history is unavailable right now.</span>
          ) : (
            <div style={{ display: "grid", gridTemplateColumns: `repeat(${Math.max(cells.length + 1, 12)}, minmax(0, 1fr))`, gap: 3 }}>
              {cells.map((s) => (
                <a
                  key={s.epoch}
                  href={txUrl(s.tx)}
                  target="_blank"
                  rel="noreferrer"
                  aria-label={`Epoch ${s.epoch} settlement`}
                  title={`#${s.epoch} ${s.allReactive === null ? "settlement (automation not checked)" : s.allReactive ? "settled by Reactive" : "settled by a direct call"}${s.time ? " · " + utc(s.time) : ""}`}
                  style={{
                    height: 36,
                    background: s.allReactive ? "var(--color-text)" : s.allReactive === null ? "repeating-linear-gradient(45deg, var(--color-divider) 0 2px, transparent 2px 6px)" : "transparent",
                    border: `2px solid ${s.allReactive === null ? "var(--color-divider)" : "var(--color-text)"}`,
                  }}
                />
              ))}
              <div title={`#${p.state.epochIndex} in progress`} style={{ height: 36, border: `2px dashed ${st.tone === "accent" ? "var(--color-accent)" : "var(--color-text)"}` }} />
            </div>
          )}
          <div className="row wrapflex xs mute" style={{ gap: 16 }}>
            <span className="row" style={{ gap: 6 }}>
              <span className="swatch" style={{ background: "var(--color-text)" }} />
              Settled by Reactive
            </span>
            <span className="row" style={{ gap: 6 }}>
              <span className="swatch" style={{ border: "2px solid var(--color-text)" }} />
              Settled by a direct call
            </span>
            {cells.some((s) => s.allReactive === null) && (
              <span className="row" style={{ gap: 6 }}>
                <span className="swatch" style={{ border: "2px solid var(--color-divider)", background: "repeating-linear-gradient(45deg, var(--color-divider) 0 2px, transparent 2px 6px)" }} />
                Not checked
              </span>
            )}
            <span className="row" style={{ gap: 6 }}>
              <span className="swatch" style={{ border: "2px dashed var(--color-text)" }} />
              Current epoch
            </span>
          </div>
        </div>
      </section>

      <section style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(210px, 1fr))", borderBottom: "2px solid var(--color-divider)", marginTop: -32 }}>
        <Kpi k="Vault value" v={usd(p.nav)} sub={`${units(tot0, 18, 3)} dWETH + ${units(tot1, 6, 0)} dUSDC · marked at ${p.markedAtOracle ? "Chainlink" : "the pool price"}`} />
        <Kpi k="Share price" v={num(sharePrice, 4)} sub="dUSDC per share at the mark · started at 1.0000" />
        <Kpi k="Swap fee" v={`${(p.lpFee / 10_000).toFixed(2)}%`} sub="dynamic · moves to the curators' weighted-median vote" />
        <Kpi
          k="Oracle"
          v={p.oracleFresh ? "Fresh" : "Stale"}
          tone={p.oracleFresh ? undefined : "accent"}
          sub={p.answers && now ? `Chainlink ETH/USD ${num(p.answers.eth, 2)} · updated ${ago(now - p.answers.ethUpdatedAt)}${dev !== null ? ` · pool ${num(dev, 0)} bps away` : ""}` : "Chainlink ETH/USD"}
        />
        <Kpi k="Unallocated buffer" v={pct(buffer / (nav || 1))} sub={`${usd(buffer)} in claims, outside every sleeve`} />
        <Kpi k="Your position" v={user.data ? units(user.data.shares, 12, 2) : "—"} sub={!w.address ? "Connect a wallet to see your shares" : user.data ? `shares · ≈ ${usd(myValue, 2)}` : "loading…"} />
      </section>

      <section className="stack" style={{ gap: 16 }}>
        <div className="between">
          <h4>Capital allocation</h4>
          <span className="xs mute">share of vault value now{last ? ` · Δ = weight change at settlement #${last.epoch}` : ""}</span>
        </div>
        {nav === 0 ? (
          <div className="stack" style={{ border: "2px dashed var(--color-divider)", padding: 28, gap: 10, alignItems: "flex-start" }}>
            <strong>No deposits yet</strong>
            <span className="small mute">The passive benchmark receives capital first. Curator sleeves are allocated after their first scored epoch.</span>
            <Link className="btn btn-primary" href="/app/vault">
              Mint test tokens and deposit
            </Link>
          </div>
        ) : (
          <>
            <div className="row" style={{ height: 32, gap: 2 }}>
              {alloc.map((a) => (
                <div key={a.key} title={`${a.name} ${pct(a.share)}`} style={{ width: `${a.share * 100}%`, height: "100%", background: a.fill }} />
              ))}
            </div>
            <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fill, minmax(230px, 1fr))", gap: "8px 28px" }}>
              {alloc.map((a) => (
                <div key={a.key} className="row line-b" style={{ gap: 9, fontSize: 14, padding: "6px 0" }}>
                  <span className="swatch" style={{ background: a.fill }} />
                  <span style={{ flex: 1 }}>{a.name}</span>
                  <strong>{pct(a.share)}</strong>
                  <span className={a.d !== undefined && a.d < -0.0005 ? "neg" : "mute"} style={{ width: 60, textAlign: "right", fontSize: 13 }}>
                    {a.d === undefined ? "—" : spp(a.d)}
                  </span>
                </div>
              ))}
            </div>
          </>
        )}
      </section>

      <div className="two" style={{ gap: 32 }}>
        <section>
          <div className="section-head">
            <h4>Leaderboard</h4>
            <Link href="/app/leaderboard" className="small">
              Full table →
            </Link>
          </div>
          {rows.slice(0, 6).map((s) => (
            <Link
              key={s.id}
              href={`/app/curator/${s.id}`}
              className="lb-row lb-mini plain"
              style={{ padding: "11px 0", background: s.isPassive ? "var(--color-surface)" : undefined }}
            >
              <span className="xs mute" style={{ paddingLeft: 4 }}>
                {s.isPassive ? "REF" : s.status === "Live" ? live.indexOf(s) + 1 : "—"}
              </span>
              <span className="ellipsis" style={{ fontWeight: 600 }}>
                {s.info.name}
              </span>
              <span className="hide-sm">
                <StatusTag s={s} />
              </span>
              <span style={{ textAlign: "right" }}>{s.status === "Probation" ? "dust" : s.status === "Retired" ? "retired" : pct(s.weight)}</span>
              <strong style={{ textAlign: "right" }} className={s.cumAlpha < 0 && s.status !== "Probation" ? "neg" : undefined}>
                {s.status === "Probation" ? <span className="mute small">paper</span> : spct(s.cumAlpha)}
              </strong>
            </Link>
          ))}
          <div className="xs mute" style={{ paddingTop: 10 }}>
            {live.length} live curators + benchmark · {probation.length} on probation · weight = allocator target · alpha = return against holding the sleeve&apos;s epoch-start tokens
          </div>
        </section>

        <section>
          <div className="section-head">
            <h4>Last settlement{last ? ` · #${last.epoch}` : ""}</h4>
            {last?.time ? <span className="xs mute">{utc(last.time)}</span> : null}
          </div>
          {!last ? (
            <div className="small mute" style={{ padding: "14px 0" }}>
              {evLoading ? "Loading settlements…" : evError ? "Settlement history is unavailable right now." : "No settlement yet."}
            </div>
          ) : (
            <div className="stack" style={{ padding: "14px 0", gap: 14 }}>
              <div className="row wrapflex" style={{ gap: 8 }}>
                {last.allClaimsOnly && <span className="tag tag-outline">0 TOKEN TRANSFERS · CLAIMS ONLY</span>}
                {last.allReactive && <span className="tag tag-outline">TRIGGERED BY REACTIVE</span>}
                {last.dueBlock !== null && <span className="xs mute">{last.block - last.dueBlock} blocks after EpochDue</span>}
              </div>
              {!last.deltas && <span className="small mute">The previous settlement is outside the loaded history, so its weight changes are not shown.</span>}
              {Object.entries(last.deltas ?? {})
                .map(([id, d]) => ({ id: Number(id), d }))
                .sort((a, b) => b.d - a.d)
                .map(({ id, d }) => (
                  <div key={id} style={{ display: "grid", gridTemplateColumns: "minmax(0,1fr) 140px 70px", gap: 12, alignItems: "center", fontSize: 14 }}>
                    <span>{p.sleeves[id]?.info.name ?? `#${id}`}</span>
                    <div style={{ height: 8, background: "var(--dw-tint)", display: "flex", justifyContent: d >= 0 ? "flex-start" : "flex-end" }}>
                      <div style={{ width: `${Math.min(100, (Math.abs(d) / maxD) * 100)}%`, background: d >= 0 ? "var(--color-text)" : "var(--color-accent)" }} />
                    </div>
                    <strong style={{ textAlign: "right" }} className={d < -0.0005 ? "neg" : undefined}>
                      {spp(d)}
                    </strong>
                  </div>
                ))}
              <div className="stack small" style={{ gap: 6, borderTop: "1px solid var(--dw-line)", paddingTop: 12 }}>
                <div className="between">
                  <span className="mute">Settle callback (Unichain Sepolia)</span>
                  <Tx h={last.tx} />
                </div>
                {last.dueTx && (
                  <div className="between">
                    <span className="mute">Swap that emitted EpochDue</span>
                    <Tx h={last.dueTx} />
                  </div>
                )}
                <div className="between">
                  <span className="mute">Reactive contract (Lasna)</span>
                  <a href={lasnaAddrUrl(D.rsc)} target="_blank" rel="noreferrer">
                    {short(D.rsc)} ↗
                  </a>
                </div>
              </div>
            </div>
          )}
        </section>
      </div>
    </>
  );
}
