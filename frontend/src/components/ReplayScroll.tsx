"use client";
import { useEffect, useMemo, useRef, useState } from "react";
import replay from "@/data/replay.json";
import { sbps } from "@/lib/format";

export const REPLAY_NAMES = ["Passive Benchmark", "VolBand", "Momentum Skew", "Mean Revert", "Tight Bleeder"];
const STEPS = 60;
const N = 900; // squares: 1 = 1/900 of vault capital

type Dot = { c: number; i: number; x: number; y: number; sx: number; sy: number; t0: number };

// facts for the captions come from every epoch of the run, so they hold even between the sampled steps
const BLEED = replay.weightBps[4];
const DAY = (e: number) => (replay.t[e] - replay.t[0]) / 86400;
const pc = (bps: number) => (bps / 100).toFixed(1);
function extreme(fromDay: number, toDay: number, pick: (a: number, b: number) => boolean) {
  let best = -1;
  for (let e = 0; e < BLEED.length; e++) if (DAY(e) >= fromDay && DAY(e) < toDay && (best < 0 || pick(BLEED[e], BLEED[best]))) best = e;
  return { bps: BLEED[best], day: Math.max(1, Math.round(DAY(best))) };
}
const LOW = extreme(9, 14, (a, b) => a < b);
const HIGH = extreme(14, 23, (a, b) => a > b);
const FINAL = BLEED[BLEED.length - 1];

function caption(day: number, e: number, w: number[], last: boolean): string {
  const b = pc(w[4]);
  const low = pc(Math.min(...BLEED.slice(0, e + 1)));
  if (last) return `Day 30: the bleeder ends at ${pc(FINAL)}% of capital. Every curator trailed holding in this month; capital went to the ones that lost least. Settings were frozen before this window was run.`;
  if (day < 1) return "Five sleeves start level in one pool, trading the same swaps. The passive full-range benchmark is one of them; Tight Bleeder is a test curator built to lose.";
  if (day < 9) return `Tight Bleeder chases every move with the narrowest range allowed and loses on most epochs. The allocator takes weight from it fast (low so far ${low}%), and it swings with its luck: it holds ${b}% now.`;
  if (day < 14) return `Around day ${LOW.day} it reaches its low, ${pc(LOW.bps)}% of capital; it holds ${b}% now. The benchmark, which lost least, carries the most.`;
  if (day < 23) return `Not a one-way ratchet: in a calm stretch the tight range earns real fees and wins weight back, up to ${pc(HIGH.bps)}% on day ${HIGH.day}. It holds ${b}% now.`;
  return `Losses resume and its weight swings with them (${b}% now). A small exploration floor keeps every sleeve able to earn its way back.`;
}

export function ReplayScroll() {
  const wrapRef = useRef<HTMLDivElement>(null);
  const boxRef = useRef<HTMLDivElement>(null);
  const canvasRef = useRef<HTMLCanvasElement>(null);
  const [step, setStep] = useState(0);
  const [hover, setHover] = useState(-1);
  const series = useMemo(() => {
    const n = replay.epochs;
    return Array.from({ length: STEPS }, (_, k) => {
      const e = Math.round((k / (STEPS - 1)) * (n - 1));
      return { e, day: (replay.t[e] - replay.t[0]) / 86400, w: replay.weightBps.map((s) => s[e]), a: replay.alphaBps.map((s) => s[e]), price: replay.price[e] };
    });
  }, []);
  const hoverRef = useRef(-1);
  hoverRef.current = hover;

  useEffect(() => {
    const cv = canvasRef.current, box = boxRef.current, wr = wrapRef.current;
    if (!cv || !box || !wr) return;
    const ctx = cv.getContext("2d")!;
    const reduce = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    let W = 0, H = 0, cw = 0, pitch = 6, cpc = 1, cur = 0, raf = 0, frame = 0;
    let colors = { ink: "#201e1d", red: "#ec3013", n7: "#605d5d", n5: "#8f8b8b", n4: "#bab6b6", tint: "#e4e0df" };
    const readColors = () => {
      const cs = getComputedStyle(document.documentElement);
      const g = (v: string, f: string) => cs.getPropertyValue(v).trim() || f;
      colors = { ink: g("--color-text", colors.ink), red: g("--color-accent", colors.red), n7: g("--color-neutral-700", colors.n7), n5: g("--color-neutral-500", colors.n5), n4: g("--color-neutral-400", colors.n4), tint: g("--color-neutral-200", colors.tint) };
    };
    const layout = () => {
      const dpr = Math.min(2, devicePixelRatio);
      W = box.clientWidth;
      H = box.clientHeight;
      cv.width = W * dpr;
      cv.height = H * dpr;
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
      cw = W / 5;
      for (pitch = 16; pitch > 2.5; pitch -= 0.5) {
        const c = Math.floor((cw - 14) / pitch);
        if (Math.ceil((0.45 * N) / c) * pitch < H - 24) break;
      }
      cpc = Math.max(1, Math.floor((cw - 14) / pitch));
    };
    const slot = (c: number, i: number) => ({ x: c * cw + 8 + (i % cpc) * pitch, y: H - 6 - pitch - Math.floor(i / cpc) * pitch });
    const target = (k: number) => {
      const t = series[k].w.map((w) => Math.round((w / 10_000) * N));
      return t;
    };
    const dots: Dot[] = [];
    target(0).forEach((n, c) => {
      for (let i = 0; i < n; i++) dots.push({ c, i: 0, x: 0, y: 0, sx: 0, sy: 0, t0: -1 });
    });
    const assign = (k: number, instant: boolean) => {
      const want = target(k);
      const now = performance.now();
      const cols: Dot[][] = [[], [], [], [], []];
      dots.forEach((d) => cols[d.c].push(d));
      const pool: Dot[] = [];
      cols.forEach((a, c) => {
        while (a.length > want[c]) pool.push(a.pop()!);
      });
      cols.forEach((a, c) => {
        while (a.length < want[c] && pool.length) {
          const d = pool.pop()!;
          d.sx = d.x;
          d.sy = d.y;
          d.t0 = now + Math.random() * 400;
          d.c = c;
          a.push(d);
        }
      });
      cols.forEach((a) =>
        a.forEach((d, i) => {
          d.i = i;
          if (instant || reduce) {
            const s = slot(d.c, i);
            d.x = s.x;
            d.y = s.y;
            d.t0 = -1;
          }
        }),
      );
    };
    readColors();
    layout();
    assign(0, true);
    const ro = new ResizeObserver(() => {
      layout();
      assign(cur, true);
    });
    ro.observe(box);

    const tick = () => {
      raf = requestAnimationFrame(tick);
      const r = wr.getBoundingClientRect();
      const prog = Math.max(0, Math.min(1, -r.top / Math.max(1, r.height - innerHeight)));
      const k = Math.round(prog * (STEPS - 1));
      while (cur !== k) {
        cur += cur < k ? 1 : -1;
        assign(cur, false);
      }
      setStep((s) => (s === k ? s : k));
      if (++frame % 30 === 0) readColors();
      const fill = [colors.n4, colors.ink, colors.n7, colors.n5, colors.red];
      ctx.clearRect(0, 0, W, H);
      const hv = hoverRef.current;
      if (hv >= 0) {
        ctx.fillStyle = colors.tint;
        ctx.fillRect(hv * cw, 0, cw, H);
      }
      ctx.fillStyle = colors.ink;
      for (let c = 1; c < 5; c++) ctx.fillRect(c * cw - 0.5, 0, 1, H);
      const sz = Math.max(2, pitch - 1.5), now = performance.now();
      for (const d of dots) {
        const s = slot(d.c, d.i);
        if (d.t0 > 0) {
          const u = Math.max(0, Math.min(1, (now - d.t0) / 1000));
          const e = u < 0.5 ? 4 * u * u * u : 1 - Math.pow(-2 * u + 2, 3) / 2;
          const cx = (d.sx + s.x) / 2, cy = Math.min(d.sy, s.y) - 50 - Math.abs(d.sx - s.x) * 0.12;
          d.x = (1 - e) * (1 - e) * d.sx + 2 * (1 - e) * e * cx + e * e * s.x;
          d.y = (1 - e) * (1 - e) * d.sy + 2 * (1 - e) * e * cy + e * e * s.y;
          if (u >= 1) d.t0 = -1;
        } else {
          d.x += (s.x - d.x) * 0.2;
          d.y += (s.y - d.y) * 0.2;
        }
        ctx.fillStyle = fill[d.c];
        ctx.fillRect(d.x, d.y, sz, sz);
      }
    };
    tick();
    return () => {
      cancelAnimationFrame(raf);
      ro.disconnect();
    };
  }, [series]);

  const cur = series[step];
  const day = Math.min(30, Math.round(cur.day));
  return (
    <div id="replay" ref={wrapRef} style={{ height: "420vh", position: "relative", borderTop: "2px solid var(--color-divider)" }}>
      <div className="wrap replay-panel" style={{ position: "sticky", top: 0, overflow: "hidden", display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(min(100%, 320px), 1fr))", columnGap: 32 }}>
        <div className="stack" style={{ justifyContent: "flex-end", padding: "20px 0 24px", maxWidth: 520 }}>
          <div className="stack" style={{ borderTop: "4px solid var(--color-text)", paddingTop: 12, gap: 8 }}>
            <div className="between">
              <span style={{ font: "800 44px/1 var(--font-heading)", letterSpacing: "-.03em" }}>Day {day}</span>
              <span className="xs mute">
                epoch {cur.e + 1} / {replay.epochs} · ETH ${cur.price.toLocaleString("en-US", { maximumFractionDigits: 0 })}
              </span>
            </div>
            <p style={{ fontSize: 16, lineHeight: 1.5, minHeight: "4.5em" }}>{caption(cur.day, cur.e, cur.w, step >= STEPS - 1)}</p>
            <div style={{ height: 3, background: "var(--color-neutral-300)" }}>
              <div style={{ height: 3, width: `${(step / (STEPS - 1)) * 100}%`, background: "var(--color-accent)" }} />
            </div>
            <span className="xs mute">
              Scroll to replay · 30 days of real 5-minute ETH/USD prices (Sep 20 – Oct 20 2026) through the real hook and PoolManager · research replay, not a return claim
            </span>
          </div>
        </div>
        <div className="stack" style={{ padding: "20px 0", minHeight: 0 }}>
          <div className="rule replay-tiles" style={{ display: "grid", gridTemplateColumns: "repeat(5, minmax(0, 1fr))" }}>
            {REPLAY_NAMES.map((n, i) => (
              <div key={n} className="stack" style={{ padding: "10px 8px 10px 0", gap: 2, minWidth: 0, background: hover === i ? "var(--color-neutral-200)" : undefined }}>
                <span className="ellipsis" style={{ fontSize: 11, fontWeight: 600, letterSpacing: ".04em" }}>
                  {n}
                </span>
                <span className="replay-val" style={{ letterSpacing: "-.02em", color: i === 4 ? "var(--color-accent)" : undefined }}>{(cur.w[i] / 100).toFixed(1)}%</span>
                <span className={`xs ${cur.a[i] < 0 ? "neg" : "mute"}`}>{sbps(cur.a[i], 0)}</span>
              </div>
            ))}
          </div>
          <div
            ref={boxRef}
            style={{ flex: 1, position: "relative", minHeight: 180, borderBottom: "2px solid var(--color-text)" }}
            onMouseMove={(e) => {
              const r = e.currentTarget.getBoundingClientRect();
              setHover(Math.floor(((e.clientX - r.left) / r.width) * 5));
            }}
            onMouseLeave={() => setHover(-1)}
          >
            <canvas ref={canvasRef} style={{ position: "absolute", inset: 0, width: "100%", height: "100%", display: "block" }} aria-label="Share of vault capital per curator over the replay" role="img" />
          </div>
          <div className="row wrapflex xs mute" style={{ gap: 16, paddingTop: 10 }}>
            <span>1 square = 1/900 of vault capital</span>
            <span>bps = cumulative excess return vs. holding</span>
          </div>
        </div>
      </div>
    </div>
  );
}
