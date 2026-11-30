"use client";
import type { ReactNode } from "react";
import type { Snapshot, SleeveView } from "@/lib/pool";
import { addrUrl, txUrl } from "@/lib/deployment";
import { clock, short } from "@/lib/format";

export function StatusTag({ s, rank }: { s: SleeveView; rank?: number }) {
  if (s.isPassive) return <span className="tag tag-bench">BENCHMARK</span>;
  const exiting = s.raw.exiting && (s.status === "Live" || s.status === "Probation");
  if (exiting) return <span className="tag tag-accent" title="The curator asked to exit; the sleeve retires at the next settlement">{s.status === "Live" ? "LIVE" : "PROBATION"} · EXITING</span>;
  if (s.status === "Live") return <span className="tag tag-live">LIVE{rank ? ` · RANK ${rank}` : ""}</span>;
  if (s.status === "Probation") return <span className="tag tag-probation">PROBATION</span>;
  return <span className="tag tag-retired">RETIRED</span>;
}

export function Strikes({ n }: { n: number }) {
  return (
    <span className="strikes" title={`${n} of 3 strategy faults`}>
      {[0, 1, 2].map((k) => (
        <span key={k} className={`strike${k < n ? " on" : ""}`} />
      ))}
    </span>
  );
}

export function Kpi({ k, v, sub, tone }: { k: string; v: ReactNode; sub?: ReactNode; tone?: "neg" | "accent" }) {
  return (
    <div className="kpi">
      <h6 className="mute">{k}</h6>
      <span className={`big${tone ? " " + tone : ""}`}>{v}</span>
      {sub !== undefined && <span className="small mute">{sub}</span>}
    </div>
  );
}

export function Skel({ w = "100%", h = 14 }: { w?: number | string; h?: number }) {
  return <div className="skel" style={{ width: w, height: h }} />;
}

export function SkelKpis({ n = 6 }: { n?: number }) {
  return (
    <div className="kpis">
      {Array.from({ length: n }, (_, i) => (
        <div key={i} className="kpi">
          <Skel w="40%" h={10} />
          <Skel w="70%" h={26} />
          <Skel w="55%" h={10} />
        </div>
      ))}
    </div>
  );
}

export const Addr = ({ a, label }: { a: string; label?: string }) => (
  <a href={addrUrl(a)} target="_blank" rel="noreferrer">
    {label ?? short(a)} ↗
  </a>
);
export const Tx = ({ h, label }: { h: string; label?: string }) => (
  <a href={txUrl(h)} target="_blank" rel="noreferrer">
    {label ?? short(h)} ↗
  </a>
);

/** Fill for a sleeve in allocation charts: stable per id; the benchmark is the grey reference. */
export function sleeveFill(s: { id: number; isPassive?: boolean }): string {
  if (s.isPassive) return "var(--color-neutral-400)";
  return ["var(--color-text)", "var(--color-neutral-700)", "var(--color-neutral-500)", "var(--color-neutral-300)"][(s.id - 1 + 4) % 4];
}

/** A tiny line chart; values in [0, max]. */
export function Spark({ values, max, w = 120, h = 28, stroke = "var(--color-text)", dashed = false, width = 1.75 }: { values: number[]; max: number; w?: number; h?: number; stroke?: string; dashed?: boolean; width?: number }) {
  if (values.length === 0) return <svg viewBox={`0 0 ${w} ${h}`} style={{ width: "100%", height: h }} />;
  const pts = values.length === 1 ? [values[0], values[0]] : values;
  const d = "M" + pts.map((v, i) => `${((i / (pts.length - 1)) * w).toFixed(1)},${(h - 2 - (Math.max(0, v) / (max || 1)) * (h - 4)).toFixed(1)}`).join("L");
  return (
    <svg viewBox={`0 0 ${w} ${h}`} preserveAspectRatio="none" style={{ width: "100%", height: h, display: "block" }} aria-hidden>
      <path d={d} fill="none" stroke={stroke} strokeWidth={width} strokeDasharray={dashed ? "3 3" : undefined} vectorEffect="non-scaling-stroke" />
    </svg>
  );
}

export type EpochStatus = { tone: "ink" | "accent"; tag: string; line: string; progress: number; due: boolean };

/** Where the current epoch stands. Epochs settle on the first swap after the boundary (afterSwap emits EpochDue and
 *  the Reactive contract calls settle), so an epoch past its boundary is "due", not late. */
export function epochStatus(p: Snapshot, now: number): EpochStatus {
  const len = p.config.epochLength;
  const ends = Number(p.state.endsAt);
  const t = now || p.timestamp;
  const left = ends - t;
  const progress = Math.min(100, Math.max(0, ((len - left) / len) * 100));
  if (!p.oracleFresh) return { tone: "accent", tag: "AWAITING ORACLE", line: "Settlement on hold until Chainlink updates", progress: 100, due: left <= 0 };
  if (p.state.phase === 1) return { tone: "accent", tag: "REALLOCATING", line: `Settled #${p.state.epochIndex}: Reactive is reallocating capital`, progress: 100, due: false };
  if (left > 0) return { tone: "ink", tag: "ACTIVE", line: `next settlement in ${clock(left)}`, progress, due: false };
  if (offOracle(p)) return { tone: "accent", tag: "DUE · PRICE GATE", line: "boundary passed: waits for arbitrage to bring the pool within range of Chainlink", progress: 100, due: true };
  return { tone: "ink", tag: "DUE", line: "boundary passed: settles on the next swap", progress: 100, due: true };
}

/** Distance of the pool spot price and its 5-minute TWAP from Chainlink, in bps (the two numbers the gate checks). */
export function gateBps(p: Snapshot): { spot: number | null; twap: number | null } {
  if (!p.oraclePrice) return { spot: null, twap: null };
  const d = (x: number) => (Math.abs(x - p.oraclePrice!) / p.oraclePrice!) * 10_000;
  return { spot: d(p.poolPrice), twap: p.twapPrice === null ? null : d(p.twapPrice) };
}

/** Spot or 5-minute TWAP further from Chainlink than the gate allows: deposits and settlement wait (withdrawals never do). */
export function offOracle(p: Snapshot): boolean {
  const g = gateBps(p);
  const lim = p.config.maxOracleDevBps;
  return (g.spot ?? 0) > lim || (g.twap ?? 0) > lim;
}
