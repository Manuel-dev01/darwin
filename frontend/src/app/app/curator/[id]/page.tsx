"use client";
import Link from "next/link";
import { useParams } from "next/navigation";
import { useMemo, useState } from "react";
import type { Abi } from "viem";
import { darwinHookAbi } from "@/abi/generated";
import { usePool, type Snapshot, type SleeveView } from "@/lib/pool";
import { history, probationHistory, settlements, useEvents, type EventsPayload, type Settlement } from "@/lib/events";
import { POOL_KEY, D, addrUrl } from "@/lib/deployment";
import { ago, num, pct, sbps, short, spct, spp, units, usd } from "@/lib/format";
import { MAX_TICK, MIN_TICK, priceFromTick, probationPasses } from "@/lib/math";
import { useTx, useWallet } from "@/lib/wallet";
import { useUser } from "@/lib/user";
import { Kpi, Skel, SkelKpis, StatusTag, Tx } from "@/components/ui";
import { TxNote } from "@/components/TxNote";
import { useNow } from "@/components/hooks";

export default function CuratorPage() {
  const { id: raw } = useParams<{ id: string }>();
  const id = Number(raw);
  const { data: p, isLoading } = usePool();
  const ev = useEvents();
  const list = useMemo(() => settlements(ev.data, (i) => p?.sleeves[i]?.info.name ?? `#${i}`), [ev.data, p]);

  if (isLoading || !p)
    return (
      <>
        <div className="stack" style={{ gap: 12 }}>
          <Skel w={120} h={12} />
          <Skel w={280} h={40} />
          <Skel w={420} h={12} />
        </div>
        <SkelKpis />
        <div className="skel" style={{ height: 180 }} />
      </>
    );
  const s = Number.isInteger(id) ? p.sleeves[id] : undefined;
  if (!s || s.status === "None")
    return (
      <div className="stack rule" style={{ padding: "64px 0", gap: 12, alignItems: "flex-start" }}>
        <h6 className="mute">Curator #{raw}</h6>
        <h1>No curator with this id</h1>
        <p className="mute" style={{ fontSize: 15 }}>
          It never registered on this pool. Retired curators stay listed until their slot is reused.
        </p>
        <Link className="btn btn-primary btn-left" href="/app/leaderboard">
          Back to leaderboard →
        </Link>
      </div>
    );
  return <Detail p={p} s={s} list={list} ev={ev.data} />;
}

function Detail({ p, s, list, ev }: { p: Snapshot; s: SleeveView; list: Settlement[]; ev: EventsPayload | undefined }) {
  const w = useWallet();
  const mine = !!w.address && w.address.toLowerCase() === s.raw.curator.toLowerCase();
  const bench = p.sleeves.find((x) => x.isPassive);
  const live = p.sleeves.filter((x) => x.status === "Live" && !x.isPassive).sort((a, b) => b.weight - a.weight);
  const rank = s.status === "Live" && !s.isPassive ? live.indexOf(s) + 1 : undefined;
  const last = list[list.length - 1];
  const d = last?.deltas[s.id];
  const hist = history(list, s.id);
  const registered = ev?.events.find((e) => e.name === "SleeveRegistered" && Number(e.args.sleeveId) === s.id);
  const promoted = ev?.events.find((e) => e.name === "SleevePromoted" && Number(e.args.sleeveId) === s.id);
  const clawed = (ev?.events ?? []).filter((e) => e.name === "PerfFeeClawedBack" && Number(e.args.sleeveId) === s.id).reduce((a, e) => a + BigInt(e.args.shares as string), 0n);
  const prob = s.status === "Probation";

  return (
    <>
      <div className="stack" style={{ gap: 10 }}>
        <Link href="/app/leaderboard" className="small">
          ← Leaderboard
        </Link>
        <div className="row wrapflex" style={{ gap: 14 }}>
          <h1>{s.info.name}</h1>
          <StatusTag s={s} rank={rank} />
          {mine && <span className="tag tag-ink">YOUR SLEEVE</span>}
        </div>
        <div className="small mute">
          {s.info.desc} · strategy <a href={addrUrl(s.raw.strategy)} target="_blank" rel="noreferrer">{short(s.raw.strategy)} ↗</a> · curator{" "}
          <a href={addrUrl(s.raw.curator)} target="_blank" rel="noreferrer">{short(s.raw.curator)} ↗</a> · sleeve #{s.id}
          {registered ? ` · registered at block ${registered.block.toLocaleString("en-US")}` : ""}
        </div>
      </div>

      <section className="kpis">
        <Kpi k="Weight" v={prob ? "dust" : pct(s.weight)} sub={d === undefined ? "allocator target" : `${spp(d)} at #${last!.epoch}`} />
        <Kpi k="Capital" v={prob ? "—" : usd(s.value)} sub={`${units(s.amount0, 18, 3)} dWETH + ${units(s.amount1, 6, 0)} dUSDC`} />
        <Kpi k="Cum. alpha" v={prob ? "paper" : spct(s.cumAlpha)} tone={!prob && s.cumAlpha < 0 ? "neg" : undefined} sub={bench && !s.isPassive ? `benchmark ${spct(bench.cumAlpha)}` : "the reference every curator is scored against"} />
        <Kpi k="Epochs scored" v={prob ? `${s.probe.epochs} / ${p.config.probationEpochs}` : String(s.raw.epochsScored)} sub={promoted ? `promoted at #${promoted.args.epochIndex}` : prob ? "paper-trading on probation" : s.isPassive ? "present since genesis" : "live since genesis"} />
        <Kpi k="Faults" v={`${s.raw.strikes} / 3`} tone={s.raw.strikes > 0 ? "neg" : undefined} sub="strategy failures at placement" />
        <Kpi k="Perf fee · stake" v={`${(s.raw.perfFeeBps / 100).toFixed(0)}% · ${s.raw.stakeShares === 0n ? "0" : units(s.raw.stakeShares, 12, 0)}`} sub="fee on excess return only · stake in shares" />
      </section>

      <Ranges p={p} s={s} bench={bench} />

      {prob && <Probation p={p} s={s} ev={ev} />}

      {!prob && (
        <div className="two">
          <AlphaBars hist={hist} />
          <section className="stack" style={{ gap: 12 }}>
            <div className="section-head">
              <h4>Capital over time</h4>
              <span className="xs mute">weight at each settlement</span>
            </div>
            <WeightLine values={hist.map((h) => h.weight)} />
            <div className="between xs mute">
              <span>{hist[0] ? `#${hist[0].epoch}` : ""}</span>
              <span>{hist.length ? `#${hist[hist.length - 1].epoch} · ${pct(hist[hist.length - 1].weight)}` : "no settlements yet"}</span>
            </div>
          </section>
        </div>
      )}

      <div className="two">
        <section className="stack" style={{ gap: 14 }}>
          <div className="section-head">
            <h4>Fee escrow</h4>
          </div>
          <EscrowBar unvested={s.raw.escrowUnvested} vested={s.raw.escrowVested} clawed={clawed} />
          <div style={{ display: "grid", gridTemplateColumns: "repeat(3, 1fr)", gap: 12 }}>
            <div>
              <h6 className="mute">Unvested</h6>
              <strong style={{ fontSize: 18 }}>{units(s.raw.escrowUnvested, 12, 2)} shares</strong>
              <div className="xs mute">{s.raw.vestLeft ? `vests over ${s.raw.vestLeft} more epochs` : "nothing vesting"}</div>
            </div>
            <div>
              <h6 className="mute">Vested</h6>
              <strong style={{ fontSize: 18 }}>{units(s.raw.escrowVested, 12, 2)} shares</strong>
              <div className="xs mute">claimable by the curator</div>
            </div>
            <div>
              <h6 className="mute">Clawed back</h6>
              <strong style={{ fontSize: 18 }} className={clawed > 0n ? "neg" : undefined}>
                {units(clawed, 12, 2)} shares
              </strong>
              <div className="xs mute">burned after losing epochs</div>
            </div>
          </div>
          <span className="small mute">
            The fee is {(s.raw.perfFeeBps / 100).toFixed(0)}% of excess return above the sleeve&apos;s high-water mark, minted as shares into escrow. It vests over 24 epochs, and losses burn unvested shares first.
          </span>
        </section>
        <FeeVote p={p} s={s} />
      </div>

      {mine && !s.isPassive && (s.status === "Live" || s.status === "Probation") && <Console p={p} s={s} />}
      {mine && <ExitClaim />}
    </>
  );
}

function Ranges({ p, s, bench }: { p: Snapshot; s: SleeveView; bench: SleeveView | undefined }) {
  const pos = s.raw.pos.slice(0, s.raw.nPos).filter((x) => x.liquidity > 0n);
  const ref = p.oraclePrice ?? p.poolPrice;
  const isFull = (l: number, u: number) => l <= MIN_TICK + 60 && u >= MAX_TICK - 60;
  const finite = pos.filter((x) => !isFull(x.tickLower, x.tickUpper)).flatMap((x) => [priceFromTick(x.tickLower), priceFromTick(x.tickUpper)]);
  const lo = Math.min(ref * 0.85, ...finite.map((v) => v * 0.97));
  const hi = Math.max(ref * 1.15, ...finite.map((v) => v * 1.03));
  const X = (v: number) => Math.max(0, Math.min(100, ((v - lo) / (hi - lo)) * 100));
  const bars = pos.map((x, i) => {
    const full = isFull(x.tickLower, x.tickUpper);
    const a = full ? lo : priceFromTick(x.tickLower), b = full ? hi : priceFromTick(x.tickUpper);
    return { key: i, l: X(a), w: X(b) - X(a), fill: i === 0 ? "var(--color-text)" : "var(--color-neutral-700)", label: full ? "Full range" : `${i === 0 ? "Base" : "Limit"} ${num(a, 0)}–${num(b, 0)}` };
  });
  if (bench && bench.id !== s.id) bars.push({ key: 9, l: 0, w: 100, fill: "var(--color-neutral-400)", label: "Benchmark (full range)" });
  const ticks = Array.from({ length: 6 }, (_, i) => lo + ((hi - lo) * i) / 5);
  const prob = s.status === "Probation";
  return (
    <section className="stack" style={{ gap: 14 }}>
      <div className="between">
        <h4>Liquidity ranges vs. price</h4>
        <span className="xs mute">dUSDC per dWETH · block {p.block.toLocaleString("en-US")}{prob ? " · probation: a dust probe at the strategy's base range" : ""}</span>
      </div>
      {bars.length === 0 ? (
        <div className="small mute" style={{ padding: "18px 0", borderTop: "1px solid var(--dw-line)" }}>
          No position right now: the sleeve&apos;s capital is idle in claims until its next placement.
        </div>
      ) : (
        <div style={{ position: "relative", borderBottom: "2px solid var(--color-divider)", paddingTop: 8 }}>
          {bars.map((r) => (
            <div key={r.key} style={{ position: "relative", height: 44, borderTop: "1px solid var(--dw-line)" }}>
              <div style={{ position: "absolute", top: 10, bottom: 10, left: `${r.l}%`, width: `${Math.max(r.w, 0.4)}%`, background: r.fill }} />
              <span className="xs" style={labelPos(r.l, r.w)}>
                {r.label}
              </span>
            </div>
          ))}
          <div style={{ position: "absolute", top: 0, bottom: 0, left: `${X(p.poolPrice)}%`, borderLeft: "2px solid var(--color-accent)" }} />
          {p.oraclePrice && <div style={{ position: "absolute", top: 0, bottom: 0, left: `${X(p.oraclePrice)}%`, borderLeft: "1px dashed var(--color-text)" }} />}
        </div>
      )}
      <div className="between xs mute">
        {ticks.map((t) => (
          <span key={t}>{num(t, 0)}</span>
        ))}
      </div>
      <div className="row wrapflex xs" style={{ gap: 18 }}>
        <span className="row" style={{ gap: 6 }}>
          <span style={{ width: 14, borderTop: "2px solid var(--color-accent)" }} />
          Pool price {num(p.poolPrice, 2)}
        </span>
        {p.oraclePrice && (
          <span className="row" style={{ gap: 6 }}>
            <span style={{ width: 14, borderTop: "1px dashed var(--color-text)" }} />
            Chainlink {num(p.oraclePrice, 2)}
          </span>
        )}
        <span className="row" style={{ gap: 6 }}>
          <span className="swatch" style={{ background: "var(--color-text)" }} />
          {s.info.short} positions
        </span>
      </div>
    </section>
  );
}

/** Range label: right of the bar if there is room, else left of it, else inside it on a plate. */
function labelPos(l: number, w: number): React.CSSProperties {
  const base: React.CSSProperties = { position: "absolute", top: 13, whiteSpace: "nowrap", padding: "0 4px" };
  if (l + w <= 70) return { ...base, left: `calc(${l + w}% + 8px)` };
  if (l >= 30) return { ...base, right: `calc(${100 - l}% + 8px)` };
  return { ...base, left: `calc(${l}% + 8px)`, background: "var(--color-bg)", color: "var(--color-text)" };
}

function AlphaBars({ hist }: { hist: { epoch: number; ret: number | null }[] }) {
  const pts = hist.filter((h) => h.ret !== null).slice(-48) as { epoch: number; ret: number }[];
  const max = Math.max(1e-6, ...pts.map((x) => Math.abs(x.ret)));
  const pos = pts.filter((x) => x.ret > 0).length;
  return (
    <section className="stack" style={{ gap: 12 }}>
      <div className="section-head">
        <h4>Alpha per epoch</h4>
        <span className="xs mute">last {pts.length} · bps vs. holding</span>
      </div>
      {pts.length === 0 ? (
        <div className="small mute" style={{ height: 140, display: "grid", placeItems: "center", border: "1px dashed var(--dw-line)" }}>
          No scored epoch yet
        </div>
      ) : (
        <div style={{ height: 140, display: "grid", gridTemplateColumns: `repeat(${Math.max(pts.length, 12)}, minmax(0, 1fr))`, gap: 2 }}>
          {pts.map((b) => (
            <div key={b.epoch} title={`#${b.epoch} ${sbps(b.ret * 1e4, 1)}`} className="stack">
              <div style={{ flex: 1, display: "flex", alignItems: "flex-end" }}>
                <div style={{ width: "100%", height: `${b.ret > 0 ? (b.ret / max) * 100 : 0}%`, background: "var(--color-text)" }} />
              </div>
              <div style={{ flex: 1, borderTop: "1px solid var(--color-divider)" }}>
                <div style={{ width: "100%", height: `${b.ret < 0 ? (-b.ret / max) * 100 : 0}%`, background: "var(--color-accent)" }} />
              </div>
            </div>
          ))}
        </div>
      )}
      <div className="between xs mute">
        <span>{pts[0] ? `#${pts[0].epoch}` : ""}</span>
        <span>
          {pos} positive · {pts.length - pos} negative{pts.length ? ` · largest ${sbps(max * 1e4, 1)}` : ""}
        </span>
        <span>{pts.length ? `#${pts[pts.length - 1].epoch}` : ""}</span>
      </div>
    </section>
  );
}

function WeightLine({ values }: { values: number[] }) {
  const W = 400, H = 140;
  if (values.length === 0) return <div className="small mute" style={{ height: H, display: "grid", placeItems: "center", border: "1px dashed var(--dw-line)" }}>No settlements yet</div>;
  const v = values.length === 1 ? [values[0], values[0]] : values;
  const max = Math.max(0.05, ...v) * 1.1;
  const pts = v.map((x, i) => `${((i / (v.length - 1)) * W).toFixed(1)},${(H - 2 - (x / max) * (H - 10)).toFixed(1)}`);
  return (
    <svg viewBox={`0 0 ${W} ${H}`} preserveAspectRatio="none" style={{ width: "100%", height: H, display: "block" }} aria-label="Weight over time">
      <path d={`M0,${H}L${pts.join("L")}L${W},${H}Z`} fill="var(--dw-tint)" />
      <path d={`M${pts.join("L")}`} fill="none" stroke="var(--color-text)" strokeWidth={2} vectorEffect="non-scaling-stroke" />
    </svg>
  );
}

function EscrowBar({ unvested, vested, clawed }: { unvested: bigint; vested: bigint; clawed: bigint }) {
  const t = Number(unvested + vested + clawed);
  if (t === 0) return <div style={{ height: 28, border: "1px dashed var(--color-divider)" }} className="xs mute row"><span style={{ padding: "0 10px" }}>No fee earned yet</span></div>;
  const seg = (x: bigint) => `${(Number(x) / t) * 100}%`;
  return (
    <div className="row" style={{ height: 28, gap: 2 }}>
      <div style={{ width: seg(unvested), height: "100%", background: "var(--color-neutral-400)" }} title="unvested" />
      <div style={{ width: seg(vested), height: "100%", background: "var(--color-text)" }} title="vested" />
      <div style={{ width: seg(clawed), height: "100%", background: "var(--color-accent)" }} title="clawed back" />
    </div>
  );
}

function FeeVote({ p, s }: { p: Snapshot; s: SleeveView }) {
  const voters = p.sleeves.filter((x) => x.status === "Live" || x.status === "Probation");
  const maxW = Math.max(0.01, ...voters.map((x) => x.weight));
  const fmt = (pips: number) => `${(pips / 10_000).toFixed(2)}%`;
  return (
    <section className="stack" style={{ gap: 14 }}>
      <div className="section-head">
        <h4>Swap fee vote</h4>
      </div>
      <div className="row wrapflex" style={{ gap: 14, alignItems: "baseline" }}>
        <span className="big" style={{ fontSize: 32 }}>{s.raw.feeVote ? fmt(s.raw.feeVote) : "—"}</span>
        <span className="small mute">{s.raw.feeVote ? `${s.info.short}'s vote` : "no vote: counts as the current fee"}</span>
      </div>
      <div className="stack small" style={{ gap: 6 }}>
        {voters.map((v) => (
          <div key={v.id} style={{ display: "grid", gridTemplateColumns: "150px 1fr 90px", gap: 10, alignItems: "center" }}>
            <span className="ellipsis">{v.info.name}</span>
            <div style={{ height: 8, background: "var(--dw-tint)" }}>
              <div style={{ height: 8, width: `${v.status === "Live" ? (v.weight / maxW) * 100 : 0}%`, background: "var(--color-text)" }} />
            </div>
            <strong style={{ textAlign: "right" }}>{v.status === "Probation" ? "— probation" : v.raw.feeVote ? fmt(v.raw.feeVote) : "no vote"}</strong>
          </div>
        ))}
      </div>
      <span className="small mute">
        Pool fee = weight-weighted median of the live curators&apos; votes, bounded {fmt(p.config.minFee)}–{fmt(p.config.maxFee)}: now <strong style={{ color: "var(--color-text)" }}>{fmt(p.lpFee)}</strong>, recomputed at every settlement.
      </span>
    </section>
  );
}

function Console({ p, s }: { p: Snapshot; s: SleeveView }) {
  const [fee, setFee] = useState(s.raw.feeVote ? (s.raw.feeVote / 10_000).toString() : (p.lpFee / 10_000).toString());
  const vote = useTx();
  const claim = useTx();
  const exit = useTx();
  const pips = Math.round(Number(fee) * 10_000);
  const feeOk = Number.isFinite(pips) && pips >= p.config.minFee && pips <= p.config.maxFee;
  const call = (t: ReturnType<typeof useTx>, functionName: string, args: readonly unknown[]) => t.run({ address: D.hook, abi: darwinHookAbi as Abi, functionName, args });
  return (
    <section className="stack surface" style={{ padding: 20, gap: 16 }}>
      <div className="between">
        <h4>Curator console</h4>
        <span className="xs mute">only this sleeve&apos;s curator can call these</span>
      </div>
      <div className="two" style={{ gap: 24 }}>
        <div className="field">
          <label>
            <span>Vote for the swap fee (%)</span>
            <span>
              {(p.config.minFee / 10_000).toFixed(2)}–{(p.config.maxFee / 10_000).toFixed(2)}%
            </span>
          </label>
          <div className="row">
            <input className="input" inputMode="decimal" value={fee} onChange={(e) => setFee(e.target.value)} aria-label="Fee vote in percent" />
            <button className="btn btn-primary" style={{ minHeight: 46 }} disabled={!feeOk || vote.status === "wallet" || vote.status === "confirming"} onClick={() => call(vote, "voteFee", [POOL_KEY, s.id, pips])}>
              Vote
            </button>
          </div>
          <TxNote t={vote} ok="Vote recorded. It counts from the next settlement." />
        </div>
        <div className="stack" style={{ gap: 10 }}>
          <button className="btn btn-secondary btn-left" disabled={s.raw.escrowVested === 0n || claim.status === "wallet" || claim.status === "confirming"} onClick={() => call(claim, "claimCuratorFees", [POOL_KEY, s.id])}>
            Claim {units(s.raw.escrowVested, 12, 2)} vested fee shares
          </button>
          <TxNote t={claim} ok="Vested shares paid to your wallet." />
          <button className="btn btn-secondary btn-left" disabled={s.raw.exiting || exit.status === "wallet" || exit.status === "confirming"} onClick={() => call(exit, "requestCuratorExit", [POOL_KEY, s.id])}>
            {s.raw.exiting ? "Exit requested: retires at the next settlement" : "Request exit"}
          </button>
          <TxNote t={exit} ok="Exit requested. The sleeve retires at the next settlement; stake and vested fees unlock 7 days later." />
          <span className="xs mute">Exit: capital returns to the vault at the next settlement, unvested fees are burned, stake + vested fees are claimable after a 7-day timelock.</span>
        </div>
      </div>
    </section>
  );
}

function ExitClaim() {
  const w = useWallet();
  const now = useNow();
  const t = useTx();
  const u = useUser(w.address);
  const state = u.data ? { shares: u.data.exitShares, unlockAt: u.data.exitUnlockAt } : null;
  if (!state || state.shares === 0n) return null;
  const locked = now < state.unlockAt;
  return (
    <section className="stack surface" style={{ padding: 20, gap: 10 }}>
      <h4>Exit claim</h4>
      <span className="small">
        {units(state.shares, 12, 2)} shares (stake + vested fees) {locked ? `unlock in ${ago(state.unlockAt - now).replace(" ago", "")}` : "are claimable now"}.
      </span>
      <button className="btn btn-primary btn-left" disabled={locked || t.status === "wallet" || t.status === "confirming"} onClick={() => t.run({ address: D.hook, abi: darwinHookAbi as Abi, functionName: "claimExit", args: [POOL_KEY] })}>
        Claim exit shares
      </button>
      <TxNote t={t} ok="Shares paid to your wallet." />
    </section>
  );
}

function Probation({ p, s, ev }: { p: Snapshot; s: SleeveView; ev: EventsPayload | undefined }) {
  const req = p.config.probationEpochs;
  const hist = probationHistory(ev, s.id);
  const done = s.probe.epochs;
  const total = req * 2;
  const passing = probationPasses(s.probe.cumVirtualWad, s.probe.cumPassiveWad);
  const cells = Array.from({ length: total }, (_, i) => {
    const h = hist.find((x) => x.epochs === i + 1);
    if (i >= done) return { k: i, bg: "transparent", border: i === done ? "var(--color-text)" : "var(--dw-line)", fg: "var(--dw-mute)", label: i + 1 === req ? "min" : "" };
    const ahead = h ? h.cumVirtual - Math.abs(h.cumVirtual) / 5 > h.cumPassive : null;
    return { k: i, bg: ahead === false ? "var(--color-accent)" : "var(--color-text)", border: ahead === false ? "var(--color-accent)" : "var(--color-text)", fg: "var(--color-bg)", label: h ? `#${h.epoch}` : "" };
  });
  const toPath = (vals: number[], min: number, max: number) => (vals.length < 2 ? "" : "M" + vals.map((v, i) => `${((i / (vals.length - 1)) * 400).toFixed(1)},${(130 - ((v - min) / (max - min || 1)) * 120).toFixed(1)}`).join("L"));
  const hv = hist.map((h) => h.cumVirtual - Math.abs(h.cumVirtual) / 5);
  const hp = hist.map((h) => h.cumPassive);
  const all = [...hv, ...hp, 0];
  const mn = Math.min(...all), mx = Math.max(...all);
  const verdict =
    s.raw.strikes > 0
      ? "A strategy fault blocks promotion: promotion needs zero faults."
      : done < req
        ? `${req - done} more scored epoch${req - done === 1 ? "" : "s"} before it can be promoted. ${done === 0 ? "No epoch scored yet." : passing ? "Currently ahead of the benchmark after the haircut." : "Currently behind the benchmark after the haircut."}`
        : passing
          ? "Eligible: ahead of the benchmark after the haircut. Promotion happens at the next settlement if a live slot is free."
          : `Behind the benchmark after the haircut. Retired unpromoted at ${total} epochs unless it catches up.`;
  return (
    <section className="stack" style={{ gap: 20 }}>
      <div className="between" style={{ alignItems: "flex-end" }}>
        <div className="stack" style={{ gap: 4 }}>
          <h6 className="mute">Probation · paper-trading with a dust position</h6>
          <h2>
            Epoch {done} of {req} minimum
          </h2>
        </div>
        <span className="tag tag-probation">PROBATION</span>
      </div>
      <div style={{ display: "grid", gridTemplateColumns: `repeat(${total}, minmax(0, 1fr))`, gap: 4 }}>
        {cells.map((c) => (
          <div key={c.k} style={{ height: 56, background: c.bg, border: `2px solid ${c.border}`, display: "flex", alignItems: "flex-end", padding: 4, fontSize: 11, color: c.fg }}>
            {c.label}
          </div>
        ))}
      </div>
      <div className="between xs mute">
        <span>registered</span>
        <span>
          {done} / {req} epochs · {total} = retired if never promoted
        </span>
        <span>epoch {total}</span>
      </div>
      <div className="two">
        <div className="stack" style={{ gap: 10 }}>
          <div className="section-head">
            <h4>Paper score vs. passive benchmark</h4>
            <span className="xs mute">cumulative clipped reward</span>
          </div>
          {hist.length < 2 ? (
            <div className="small mute" style={{ height: 150, display: "grid", placeItems: "center", border: "1px dashed var(--dw-line)" }}>
              {hist.length === 0 ? "No probation epoch scored yet" : "One epoch scored; the chart starts at two"}
            </div>
          ) : (
            <svg viewBox="0 0 400 140" preserveAspectRatio="none" style={{ width: "100%", height: 150, display: "block" }}>
              <line x1="0" y1={130 - ((0 - mn) / (mx - mn || 1)) * 120} x2="400" y2={130 - ((0 - mn) / (mx - mn || 1)) * 120} stroke="var(--color-divider)" vectorEffect="non-scaling-stroke" />
              <path d={toPath(hp, mn, mx)} fill="none" stroke="var(--color-neutral-500)" strokeDasharray="4 3" strokeWidth={1.5} vectorEffect="non-scaling-stroke" />
              <path d={toPath(hv, mn, mx)} fill="none" stroke="var(--color-text)" strokeWidth={2} vectorEffect="non-scaling-stroke" />
            </svg>
          )}
          <div className="row wrapflex xs" style={{ gap: 18 }}>
            <span>— Agent after 20% haircut <strong>{num(Number(s.probe.cumVirtualWad) / 1e18 - Math.abs(Number(s.probe.cumVirtualWad) / 1e18) / 5, 3)}</strong></span>
            <span className="mute">
              - - Passive benchmark <strong>{num(Number(s.probe.cumPassiveWad) / 1e18, 3)}</strong>
            </span>
          </div>
        </div>
        <div className="stack small" style={{ gap: 10 }}>
          <div className="section-head">
            <h4>Outcome rule</h4>
          </div>
          <p>
            Promoted to live once it has {req} scored epochs, no faults, and its cumulative reward after a 20% haircut beats the passive benchmark&apos;s over the same epochs. Retired unpromoted at {total} epochs; stake returns after the exit timelock.
          </p>
          <p className="mute">{verdict}</p>
        </div>
      </div>
    </section>
  );
}
