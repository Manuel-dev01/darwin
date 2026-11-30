import { formatUnits } from "viem";

const MINUS = "−";
export const signed = (n: number, s: string) => (n > 0 ? "+" : n < 0 ? MINUS : "") + s;

/** Performance fee from bps, keeping up to two decimals: 1250 -> "12.5%", 40 -> "0.4%". */
export function feePct(bps: number): string {
  return `${Number((bps / 100).toFixed(2))}%`;
}
export function pct(x: number, digits = 1): string {
  return (x * 100).toFixed(digits) + "%";
}
/** Signed percent from a fraction: 0.0247 -> "+2.47%". */
export function spct(x: number, digits = 2): string {
  return signed(x, Math.abs(x * 100).toFixed(digits) + "%");
}
/** Signed bps. */
export function sbps(bps: number, digits = 0): string {
  return signed(bps, Math.abs(bps).toFixed(digits) + " bps");
}
/** Signed percentage points from fractions. */
export function spp(x: number, digits = 1): string {
  if (Math.abs(x * 100) < 0.05) return "0.0 pp";
  return signed(x, Math.abs(x * 100).toFixed(digits) + " pp");
}
export function num(x: number, digits = 2): string {
  return x.toLocaleString("en-US", { minimumFractionDigits: digits, maximumFractionDigits: digits });
}
export function usd(rawUsdc: bigint | number, digits = 0): string {
  const v = typeof rawUsdc === "bigint" ? Number(rawUsdc) / 1e6 : rawUsdc / 1e6;
  return "$" + num(v, digits);
}
export function units(x: bigint, decimals: number, digits = 4): string {
  return num(Number(formatUnits(x, decimals)), digits);
}
export const short = (a?: string, n = 4) => (a ? `${a.slice(0, 2 + n)}…${a.slice(-n)}` : "");

export function clock(seconds: number): string {
  const s = Math.max(0, Math.floor(seconds));
  const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), r = s % 60;
  const mm = String(m).padStart(2, "0"), ss = String(r).padStart(2, "0");
  return h > 0 ? `${h}:${mm}:${ss}` : `${mm}:${ss}`;
}
export function ago(seconds: number): string {
  const s = Math.max(0, Math.floor(seconds));
  if (s < 60) return `${s}s ago`;
  if (s < 3600) return `${Math.floor(s / 60)}m ago`;
  if (s < 86400) return `${Math.floor(s / 3600)}h ${Math.floor((s % 3600) / 60)}m ago`;
  return `${Math.floor(s / 86400)}d ${Math.floor((s % 86400) / 3600)}h ago`;
}
export function utc(ts: number): string {
  return new Date(ts * 1000).toISOString().replace("T", " ").slice(0, 19) + " UTC";
}
export function hm(ts: number): string {
  return new Date(ts * 1000).toISOString().slice(11, 19);
}
