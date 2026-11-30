"use client";
import Link from "next/link";
import { useEffect, useMemo, useState } from "react";
import { usePool, type SleeveView } from "@/lib/pool";
import { history, occupancyStart, settlements, useEvents, type EventsPayload, type Settlement } from "@/lib/events";
import { feePct, pct, short, spct, spp, units, usd } from "@/lib/format";
import { probationPasses } from "@/lib/math";
import { Skel, Spark, StatusTag, Strikes } from "@/components/ui";

type Filter = "All" | "Live" | "Probation" | "Retired";
type SortKey = "weight" | "alpha" | "epochs" | "fee" | "stake" | "capital";
const COLS = "40px minmax(220px,1.8fr) 108px minmax(140px,1.1fr) 96px 96px 80px 70px 72px 90px 124px";

export default function Leaderboard() {
  const { data: p, isLoading } = usePool();
  const ev = useEvents();
  const [filter, setFilter] = useState<Filter>("All");
  const [sort, setSort] = useState<SortKey>("weight");
  const [layout, setLayout] = useState<"table" | "multiples">("table");
  useEffect(() => {
    if (matchMedia("(max-width: 640px)").matches) setLayout("multiples");
  }, []);
  const list = useMemo(() => settlements(ev.data, (id) => p?.sleeves[id]?.info.name ?? `#${id}`), [ev.data, p]);
  const last = list[list.length - 1];

  const sorted = useMemo(() => {
    if (!p) return { bench: undefined, others: [] as SleeveView[], live: [] as SleeveView[] };
    const key: Record<SortKey, (s: SleeveView) => number> = {
      weight: (s) => s.weight,
      alpha: (s) => s.cumAlpha,
      epochs: (s) => (s.status === "Probation" ? s.probe.epochs : s.raw.epochsScored),
      fee: (s) => s.raw.perfFeeBps,
      stake: (s) => Number(s.raw.stakeShares),
      capital: (s) => Number(s.value),
    };
    const all = p.sleeves.filter((s) => s.status !== "None");
    const bench = all.find((s) => s.isPassive);
    const others = all
      .filter((s) => !s.isPassive && (filter === "All" || s.status === filter))
      .sort((a, b) => key[sort](b) - key[sort](a) || b.cumAlpha - a.cumAlpha);
    const live = all.filter((s) => s.status === "Live" && !s.isPassive).sort((a, b) => b.weight - a.weight);
    return { bench, others, live };
  }, [p, filter, sort]);

  const rows = sorted.bench ? [sorted.bench, ...sorted.others] : sorted.others;
  const maxW = Math.max(0.01, ...rows.map((s) => s.weight));
  const maxHist = Math.max(0.01, ...list.flatMap((s) => Object.values(s.weights)));
  const rankOf = (s: SleeveView) => (s.isPassive ? "REF" : s.status === "Live" ? String(sorted.live.indexOf(s) + 1) : "—");

  return (
    <>
      <div className="between" style={{ alignItems: "flex-end", gap: 16 }}>
        <div className="stack" style={{ gap: 6 }}>
          <h1>Leaderboard</h1>
          <div className="small mute">
            {p ? `Epoch #${p.state.epochIndex} · ${ev.error ? "settlement history unavailable" : `weights from settlement #${last?.epoch ?? "—"}`} · ` : ""}alpha = return against holding the sleeve&apos;s epoch-start tokens, summed over scored epochs
          </div>
        </div>
        <div className="row wrapflex" style={{ gap: 12 }}>
          <div className="seg" role="group" aria-label="Status filter">
            {(["All", "Live", "Probation", "Retired"] as Filter[]).map((f) => (
              <button key={f} className="seg-opt" aria-pressed={filter === f} onClick={() => setFilter(f)}>
                {f}
              </button>
            ))}
          </div>
          <div className="seg" role="group" aria-label="Layout">
            <button className="seg-opt" aria-pressed={layout === "table"} onClick={() => setLayout("table")}>
              Table
            </button>
            <button className="seg-opt" aria-pressed={layout === "multiples"} onClick={() => setLayout("multiples")}>
              Small multiples
            </button>
          </div>
        </div>
      </div>

      {layout === "table" ? (
        <section className="table-scroll">
          <div style={{ minWidth: 1160 }}>
            <div className="lb-row lb-head" style={{ gridTemplateColumns: COLS }}>
              {(
                [
                  ["#", null, "left"],
                  ["Curator", null, "left"],
                  ["Status", null, "left"],
                  ["Weight · Δ", "weight", "left"],
                  ["Capital", "capital", "right"],
                  ["Cum. alpha", "alpha", "right"],
                  ["Epochs", "epochs", "right"],
                  ["Faults", null, "center"],
                  ["Perf fee", "fee", "right"],
                  ["Stake", "stake", "right"],
                  ["Weight trend", null, "left"],
                ] as [string, SortKey | null, "left" | "right" | "center"][]
              ).map(([label, k, align]) =>
                k ? (
                  <button key={label} className="th" style={{ textAlign: align }} aria-sort={sort === k ? "descending" : "none"} onClick={() => setSort(k)}>
                    {label}
                    {sort === k ? " ↓" : ""}
                  </button>
                ) : (
                  <span key={label} className="th" style={{ textAlign: align }}>
                    {label}
                  </span>
                ),
              )}
            </div>
            {isLoading || !p
              ? Array.from({ length: 5 }, (_, i) => (
                  <div key={i} className="lb-row" style={{ gridTemplateColumns: COLS, padding: "18px 0" }}>
                    {Array.from({ length: 11 }, (_, k) => (
                      <Skel key={k} w={k === 1 ? "70%" : "80%"} />
                    ))}
                  </div>
                ))
              : rows.map((s) => <Row key={s.id} s={s} rank={rankOf(s)} maxW={maxW} last={last} list={list} ev={ev.data} maxHist={maxHist} probationEpochs={p.config.probationEpochs} />)}
            {p && sorted.others.length === 0 && (
              <div className="stack" style={{ padding: "28px 0", gap: 10, alignItems: "flex-start" }}>
                {filter === "All" ? (
                  <>
                    <h4>No curators registered yet</h4>
                    <span className="small mute">Only the passive benchmark is running. The first curator to register starts on probation and paper-trades against it.</span>
                    <Link className="btn btn-primary" href="/app/curate">
                      Become a curator
                    </Link>
                  </>
                ) : (
                  <span className="small mute">No curators with this status.</span>
                )}
              </div>
            )}
          </div>
        </section>
      ) : (
        <section style={{ display: "grid", gridTemplateColumns: "repeat(auto-fill, minmax(min(100%, 300px), 1fr))", borderTop: "2px solid var(--color-divider)" }}>
          {rows.map((s) => {
            const h = history(list, s.id, occupancyStart(ev.data, s.id)).map((x) => x.weight);
            const bh = sorted.bench ? history(list, sorted.bench.id).map((x) => x.weight) : [];
            return (
              <Link key={s.id} href={`/app/curator/${s.id}`} className="plain stack" style={{ padding: "18px 20px 20px 0", marginRight: 20, borderBottom: "2px solid var(--color-divider)", gap: 12 }}>
                <div className="between">
                  <span className="small mute">{rankOf(s)}</span>
                  <StatusTag s={s} />
                </div>
                <div className="stack" style={{ gap: 2 }}>
                  <h4>{s.info.name}</h4>
                  <span className="xs mute">{s.info.desc}</span>
                </div>
                <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: 12 }}>
                  <div>
                    <h6 className="mute" style={{ marginBottom: 2 }}>Weight</h6>
                    <span className="big">{s.status === "Probation" ? "dust" : pct(s.weight)}</span>
                  </div>
                  <div>
                    <h6 className="mute" style={{ marginBottom: 2 }}>Cum. alpha</h6>
                    <span className={`big${s.cumAlpha < 0 ? " neg" : ""}`}>{spct(s.cumAlpha)}</span>
                  </div>
                </div>
                <div style={{ position: "relative", height: 80, borderBottom: "1px solid var(--color-divider)" }}>
                  <div style={{ position: "absolute", inset: 0 }}>
                    <Spark values={bh} max={maxHist} w={300} h={80} stroke="var(--color-neutral-500)" dashed width={1} />
                  </div>
                  <div style={{ position: "absolute", inset: 0 }}>
                    <Spark values={h} max={maxHist} w={300} h={80} stroke={s.cumAlpha < 0 ? "var(--color-accent)" : "var(--color-text)"} dashed={s.status === "Probation"} width={2} />
                  </div>
                </div>
                <div className="between xs mute">
                  <span>{s.status === "Probation" ? `${s.probe.epochs} probation epochs` : `${s.raw.epochsScored} epochs`}</span>
                  <span className="row" style={{ gap: 4 }}>
                    faults <Strikes n={s.raw.strikes} />
                  </span>
                  <span>fee {feePct(s.raw.perfFeeBps)}</span>
                </div>
              </Link>
            );
          })}
        </section>
      )}

      <div className="row wrapflex xs mute" style={{ gap: "8px 28px", borderTop: "2px solid var(--color-divider)", paddingTop: 12 }}>
        <span>Weight = the allocator&apos;s share of vault capital for the sleeve</span>
        <span>Faults: a strategy that fails or breaks a guardrail at placement gets a fault; 3 retire it</span>
        <span>Probation: paper-trading epochs scored / required ({p?.config.probationEpochs ?? 6}), retired unpromoted at twice that</span>
        <span>Trend = weight at each settlement</span>
      </div>
    </>
  );
}

function Row({ s, rank, maxW, last, list, ev, maxHist, probationEpochs }: { s: SleeveView; rank: string; maxW: number; last: Settlement | undefined; list: Settlement[]; ev: EventsPayload | undefined; maxHist: number; probationEpochs: number }) {
  const d = last?.deltas?.[s.id];
  const trend = history(list, s.id, occupancyStart(ev, s.id)).map((x) => x.weight);
  const prob = s.status === "Probation";
  const paper = s.probe.epochs === 0 ? null : probationPasses(s.probe.cumVirtualWad, s.probe.cumPassiveWad) ? "ahead" : "behind";
  return (
    <Link href={`/app/curator/${s.id}`} className="lb-row plain" style={{ gridTemplateColumns: COLS, background: s.isPassive ? "var(--color-surface)" : undefined, borderBottom: s.isPassive ? "2px solid var(--color-divider)" : undefined }}>
      <span className="small mute" style={{ paddingLeft: 6 }}>
        {rank}
      </span>
      <div className="stack" style={{ gap: 2, minWidth: 0 }}>
        <span style={{ fontWeight: 600, fontSize: 15 }}>{s.info.name}</span>
        <span className="xs mute ellipsis">
          {short(s.raw.strategy)} · {s.info.desc}
        </span>
      </div>
      <span>
        <StatusTag s={s} />
      </span>
      <div className="stack" style={{ gap: 5 }}>
        <div className="between" style={{ fontSize: 14 }}>
          <strong>{prob ? "dust" : pct(s.weight)}</strong>
          <span className={d !== undefined && d < -0.0005 ? "neg" : "mute"} style={{ fontSize: 13 }}>
            {d === undefined ? "—" : spp(d)}
          </span>
        </div>
        <div style={{ height: 4, background: "var(--dw-tint)" }}>
          <div style={{ height: 4, width: `${Math.min(100, (s.weight / maxW) * 100)}%`, background: s.isPassive ? "var(--color-neutral-500)" : s.cumAlpha < 0 ? "var(--color-accent)" : "var(--color-text)" }} />
        </div>
      </div>
      <span style={{ textAlign: "right", fontSize: 14 }}>{prob ? "—" : usd(s.value)}</span>
      {prob ? (
        <span style={{ textAlign: "right", fontSize: 13 }} className={paper === "behind" ? "neg" : "mute"} title="paper score after the 20% haircut vs the benchmark">
          {paper === null ? "not scored" : `paper ${paper}`}
        </span>
      ) : (
        <strong style={{ textAlign: "right", fontSize: 15 }} className={s.cumAlpha < 0 ? "neg" : undefined}>
          {spct(s.cumAlpha)}
        </strong>
      )}
      <span style={{ textAlign: "right", fontSize: 14 }}>{prob ? `${s.probe.epochs} / ${probationEpochs}` : s.raw.epochsScored}</span>
      <span style={{ textAlign: "center" }}>{s.isPassive ? <span className="xs mute">—</span> : <Strikes n={s.raw.strikes} />}</span>
      <span style={{ textAlign: "right", fontSize: 14 }}>{feePct(s.raw.perfFeeBps)}</span>
      <span style={{ textAlign: "right", fontSize: 14 }}>{s.raw.stakeShares === 0n ? "—" : units(s.raw.stakeShares, 12, 0)}</span>
      <Spark values={trend} max={maxHist} stroke={s.isPassive ? "var(--color-neutral-500)" : s.cumAlpha < 0 ? "var(--color-accent)" : "var(--color-text)"} dashed={prob} />
    </Link>
  );
}
