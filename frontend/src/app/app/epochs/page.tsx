"use client";
import { useMemo, useState } from "react";
import { usePool } from "@/lib/pool";
import { settlements, useEvents } from "@/lib/events";
import { D, lasnaAddrUrl } from "@/lib/deployment";
import { hm, sbps, short, spp, usd } from "@/lib/format";
import { Skel, Tx, epochStatus } from "@/components/ui";
import { useNow } from "@/components/hooks";

export default function Epochs() {
  const { data: p } = usePool();
  const ev = useEvents();
  const now = useNow();
  const [shown, setShown] = useState(20);
  const list = useMemo(() => settlements(ev.data, (id) => p?.sleeves[id]?.info.name ?? `#${id}`).reverse(), [ev.data, p]);
  const st = p ? epochStatus(p, now) : null;
  const nameOf = (id: number) => p?.sleeves[id]?.info.name ?? `#${id}`;

  return (
    <div className="stack" style={{ gap: 20, maxWidth: 1100 }}>
      <div className="between" style={{ alignItems: "flex-end" }}>
        <div className="stack" style={{ gap: 6 }}>
          <h1>Epoch activity</h1>
          <div className="small mute">Every settlement on the live pool. Reactive Network triggers them; capital moves between sleeves as ERC-6909 claims.</div>
        </div>
        {p && st && (
          <span style={{ fontSize: 14 }}>
            #{p.state.epochIndex} · <strong>{st.line}</strong>
          </span>
        )}
      </div>

      <div className="rule">
        {ev.error && (
          <div className="banner-err row wrapflex" style={{ padding: "14px 16px", marginTop: 16, gap: "12px 20px", fontSize: 14 }}>
            <strong>Event history unavailable</strong>
            <span style={{ flex: 1, minWidth: 220 }}>Couldn&apos;t load settlement events. On-chain state is unaffected.</span>
            <button className="btn" onClick={() => ev.refetch()}>
              Retry
            </button>
          </div>
        )}
        {ev.data?.source === "rpc" && (
          <div className="xs mute" style={{ padding: "10px 0" }}>
            Showing the last ~14 hours only: {ev.data.fallbackReason ?? "full history is unavailable"}, and the public RPC returns at most 1,000 blocks of logs per call.
          </div>
        )}
        {ev.data?.truncated && (
          <div className="xs mute" style={{ padding: "10px 0" }}>
            History is longer than the indexer page limit; the newest events may be missing.
          </div>
        )}
        {ev.isLoading &&
          Array.from({ length: 4 }, (_, i) => (
            <div key={i} className="epoch-row">
              <div className="stack" style={{ gap: 8 }}>
                <Skel w="70%" h={26} />
                <Skel w="60%" h={10} />
              </div>
              <div className="stack" style={{ gap: 10 }}>
                <Skel w="40%" h={18} />
                <Skel h={12} />
                <Skel w="50%" h={12} />
              </div>
            </div>
          ))}
        {!ev.isLoading && !ev.error && list.length === 0 && (
          <div className="stack" style={{ padding: "40px 0", gap: 10 }}>
            <h4>No settlements yet</h4>
            <span className="small mute">The first epoch settles on the first swap after its boundary. The Reactive contract triggers it automatically.</span>
          </div>
        )}
        {list.slice(0, shown).map((s) => {
          const ids = [...new Set([...Object.keys(s.weights), ...Object.keys(s.deltas ?? {})].map(Number))];
          const moves = ids
            .map((id) => ({ id, d: s.deltas ? (s.deltas[id] ?? 0) : null, r: s.returns[id] }))
            .sort((a, b) => (b.d ?? s.weights[b.id] ?? 0) - (a.d ?? s.weights[a.id] ?? 0));
          const gas = s.callbacks.reduce((a, h) => a + Number(ev.data?.txs[h]?.gasUsed ?? 0), 0);
          return (
            <article key={s.epoch} id={`e${s.epoch}`} className="epoch-row">
              <div className="stack" style={{ gap: 4 }}>
                <span className="big" style={{ fontSize: 30 }}>
                  #{s.epoch}
                </span>
                <span className="xs mute">{s.time ? `${hm(s.time)} UTC` : `block ${s.block}`}</span>
                {s.time && <span className="xs mute">{new Date(s.time * 1000).toISOString().slice(0, 10)}</span>}
              </div>
              <div className="stack" style={{ gap: 12, minWidth: 0 }}>
                <div className="row wrapflex" style={{ gap: 8 }}>
                  {s.allClaimsOnly === true && <span className="tag tag-outline">0 TOKEN TRANSFERS · CLAIMS ONLY</span>}
                  {s.allClaimsOnly === false && <span className="tag tag-accent">TOKEN TRANSFER IN CALLBACK</span>}
                  {s.allReactive === true && <span className="tag tag-outline">TRIGGERED BY REACTIVE</span>}
                  {s.allReactive === false && <span className="tag tag-retired">DIRECT CALL</span>}
                  <span className="small mute">
                    {s.dueBlock !== null ? `Settled ${s.block - s.dueBlock} blocks after EpochDue` : s.epoch === 0 ? "Genesis settlement" : ""}
                    {s.callbacks.length > 1 ? ` · ${s.callbacks.length} callbacks` : ""}
                    {gas ? ` · ${(gas / 1e6).toFixed(2)}M gas` : ""} · vault {usd(s.nav)}
                    {s.nudges.length ? ` · ${s.nudges.length} keeper nudge${s.nudges.length > 1 ? "s" : ""} from swaps while it was stalled` : ""}
                  </span>
                </div>
                {s.notes.length > 0 && <div className="small">{s.notes.join(" · ")}</div>}
                <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fill, minmax(min(100%, 220px), 1fr))", gap: "6px 20px" }}>
                  {moves.map((m) => (
                    <div key={m.id} className="between line-b" style={{ fontSize: 14, padding: "4px 0", alignItems: "center", flexWrap: "nowrap" }}>
                      <span className="ellipsis">{nameOf(m.id)}</span>
                      <span className="row nowrap" style={{ gap: 10 }}>
                        {m.r !== undefined && <span className={`xs ${m.r < -5e-6 ? "neg" : "mute"}`}>{sbps(m.r * 1e4, 1)}</span>}
                        <strong className={m.d !== null && m.d < -0.0005 ? "neg" : undefined} title={m.d === null ? "previous settlement not loaded" : undefined}>
                          {m.d === null ? "—" : spp(m.d)}
                        </strong>
                      </span>
                    </div>
                  ))}
                </div>
                <div className="row wrapflex small" style={{ gap: "6px 20px" }}>
                  {s.callbacks.map((h, i) => (
                    <Tx key={h} h={h} label={`${i === 0 ? "Settle" : "Reallocate"} ${short(h)}`} />
                  ))}
                  {s.dueTx && <Tx h={s.dueTx} label={`EpochDue swap ${short(s.dueTx)}`} />}
                  <a href={lasnaAddrUrl(D.rsc)} target="_blank" rel="noreferrer">
                    Reactive Lasna RSC ↗
                  </a>
                </div>
              </div>
            </article>
          );
        })}
      </div>
      <div className="xs mute">Per sleeve: this epoch&apos;s excess return (bps) and the weight change it caused (percentage points).</div>
      {list.length > shown && (
        <button className="btn btn-secondary btn-left" style={{ alignSelf: "flex-start" }} onClick={() => setShown((n) => n + 20)}>
          Load older epochs
        </button>
      )}
    </div>
  );
}
