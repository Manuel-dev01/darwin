/**
 * Pure range policy for the SignedRangeStrategy curator, plus a TypeScript port of the on-chain guardrails
 * (src/libraries/Guardrails.sol). The policy only ever returns proposals that pass the port.
 */
import { MAX_TICK, MIN_TICK } from "./price.js";

export interface GuardrailParams {
  tickSpacing: number;
  minWidth: number;
  maxWidth: number;
  maxOffset: number;
}

export interface Ranges {
  baseLower: number;
  baseUpper: number;
  /** limitLower == limitUpper means "no limit range". */
  limitLower: number;
  limitUpper: number;
}

export interface TickSample {
  /** unix seconds */
  t: number;
  tick: number;
}

export interface PolicyParams {
  /** width = k * sigma(epoch) */
  k: number;
  /** horizon the base range is sized for (seconds); normally the signing interval / validity */
  epochSec: number;
  /** width used before there is enough history to estimate sigma */
  fallbackWidth: number;
  /** number of most recent samples used for the momentum signal */
  momentumWindow: number;
  /** |drift| below this many ticks means "no momentum", so no limit range */
  momentumMinTicks: number;
  /** near-edge gap of the limit range, as a fraction of sigma (capped at maxOffset) */
  limitGapSigma: number;
  /** limit range width as a fraction of the base width */
  limitWidthFraction: number;
}

export const DEFAULT_GUARDRAILS: GuardrailParams = { tickSpacing: 60, minWidth: 120, maxWidth: 20000, maxOffset: 1200 };

export function defaultPolicyParams(tickSpacing: number, epochSec = 300): PolicyParams {
  return {
    k: 4,
    epochSec,
    fallbackWidth: 20 * tickSpacing,
    momentumWindow: 6,
    momentumMinTicks: tickSpacing,
    limitGapSigma: 0.5,
    limitWidthFraction: 0.5,
  };
}

// ---------------------------------------------------------------------------------------------------------------
// Integer helpers (exact for int24-sized values)
// ---------------------------------------------------------------------------------------------------------------

/** Floor division toward -infinity. */
export function floorDiv(a: number, b: number): number {
  if (!Number.isInteger(a) || !Number.isInteger(b) || b === 0) throw new RangeError("floorDiv expects integers, b != 0");
  const q = Math.trunc(a / b);
  return (a % b !== 0 && a < 0 !== b < 0 ? q - 1 : q) + 0; // + 0 normalises -0
}

/** Largest multiple of s that is <= t. */
export function alignDown(t: number, s: number): number {
  return floorDiv(t, s) * s + 0;
}

/** Smallest multiple of s that is >= t. */
export function alignUp(t: number, s: number): number {
  return -floorDiv(-t, s) * s + 0;
}

/** TickMath.minUsableTick: (MIN_TICK / tickSpacing) * tickSpacing with Solidity truncation. */
export function minUsableTick(tickSpacing: number): number {
  return Math.trunc(MIN_TICK / tickSpacing) * tickSpacing;
}

export function maxUsableTick(tickSpacing: number): number {
  return Math.trunc(MAX_TICK / tickSpacing) * tickSpacing;
}

/** Solidity int256 (a + b) / 2, truncated toward zero. */
function solidityMid(a: number, b: number): number {
  return Math.trunc((a + b) / 2);
}

export const NO_LIMIT = { limitLower: 0, limitUpper: 0 } as const;

export function hasLimit(r: Ranges): boolean {
  return r.limitLower !== r.limitUpper;
}

// ---------------------------------------------------------------------------------------------------------------
// Guardrails port
// ---------------------------------------------------------------------------------------------------------------

export type GuardrailError =
  | "EmptyRange"
  | "Misaligned"
  | "OutOfBounds"
  | "WidthOutOfBounds"
  | "BaseMustContainOracle"
  | "OffsetTooLarge"
  | "LimitMustBeOneSided";

export type CheckResult = { ok: true; hasLimit: boolean } | { ok: false; error: GuardrailError };

export function isFullRange(lower: number, upper: number, tickSpacing: number): boolean {
  return lower === minUsableTick(tickSpacing) && upper === maxUsableTick(tickSpacing);
}

export function checkRange(lower: number, upper: number, p: GuardrailParams): GuardrailError | null {
  if (lower >= upper) return "EmptyRange";
  if (lower % p.tickSpacing !== 0 || upper % p.tickSpacing !== 0) return "Misaligned";
  if (lower < minUsableTick(p.tickSpacing) || upper > maxUsableTick(p.tickSpacing)) return "OutOfBounds";
  if (isFullRange(lower, upper, p.tickSpacing)) return null;
  const width = upper - lower;
  if (width < p.minWidth || width > p.maxWidth) return "WidthOutOfBounds";
  return null;
}

/** Mirrors Guardrails.checkProposal: returns the first error the contract would revert with, or ok. */
export function checkProposal(r: Ranges, oracleTick: number, p: GuardrailParams): CheckResult {
  const baseErr = checkRange(r.baseLower, r.baseUpper, p);
  if (baseErr) return { ok: false, error: baseErr };
  if (oracleTick < r.baseLower || oracleTick >= r.baseUpper) return { ok: false, error: "BaseMustContainOracle" };
  if (!isFullRange(r.baseLower, r.baseUpper, p.tickSpacing)) {
    const mid = solidityMid(r.baseLower, r.baseUpper);
    if (Math.abs(mid - oracleTick) > p.maxOffset) return { ok: false, error: "OffsetTooLarge" };
  }
  if (!hasLimit(r)) return { ok: true, hasLimit: false };
  const limErr = checkRange(r.limitLower, r.limitUpper, p);
  if (limErr) return { ok: false, error: limErr };
  let gap: number;
  if (r.limitLower > oracleTick) gap = r.limitLower - oracleTick;
  else if (r.limitUpper <= oracleTick) gap = oracleTick - r.limitUpper;
  else return { ok: false, error: "LimitMustBeOneSided" };
  if (gap > p.maxOffset) return { ok: false, error: "OffsetTooLarge" };
  return { ok: true, hasLimit: true };
}

export function validateGuardrailParams(p: GuardrailParams): void {
  const ints = [p.tickSpacing, p.minWidth, p.maxWidth, p.maxOffset];
  if (!ints.every(Number.isInteger)) throw new Error("guardrail params must be integers");
  if (p.tickSpacing <= 0) throw new Error("tickSpacing must be positive");
  // Same checks the hook applies to its pool config.
  if (p.minWidth < p.tickSpacing || p.maxWidth < p.minWidth || p.maxOffset <= 0) {
    throw new Error("invalid guardrails: need minWidth >= tickSpacing, maxWidth >= minWidth, maxOffset > 0");
  }
}

// ---------------------------------------------------------------------------------------------------------------
// Signals
// ---------------------------------------------------------------------------------------------------------------

/**
 * Standard deviation of tick changes, normalised per sqrt(second) and scaled to `epochSec`.
 * Returns null when fewer than two changes are available.
 */
export function epochSigmaTicks(history: readonly TickSample[], epochSec: number): number | null {
  const xs: number[] = [];
  for (let i = 1; i < history.length; i++) {
    const a = history[i - 1];
    const b = history[i];
    if (!a || !b) continue;
    const dt = b.t - a.t;
    if (dt <= 0) continue;
    xs.push((b.tick - a.tick) / Math.sqrt(dt));
  }
  if (xs.length < 2) return null;
  const mean = xs.reduce((s, x) => s + x, 0) / xs.length;
  const variance = xs.reduce((s, x) => s + (x - mean) ** 2, 0) / (xs.length - 1);
  return Math.sqrt(variance) * Math.sqrt(epochSec);
}

/** Net tick drift over the last `window` samples (last - first). */
export function momentumTicks(history: readonly TickSample[], window: number): number {
  if (history.length < 2 || window < 2) return 0;
  const recent = history.slice(-window);
  const first = recent[0];
  const last = recent[recent.length - 1];
  return first && last ? last.tick - first.tick : 0;
}

// ---------------------------------------------------------------------------------------------------------------
// Policy
// ---------------------------------------------------------------------------------------------------------------

export interface PolicyResult {
  ranges: Ranges;
  meta: {
    sigma: number | null;
    targetWidth: number;
    baseWidth: number;
    fullRange: boolean;
    momentum: number;
    limitSide: "above" | "below" | "none";
  };
}

/** Base range of width `w` (multiple of tickSpacing) that contains t, centred as close to t as alignment allows. */
function placeBase(t: number, w: number, p: GuardrailParams, minU: number, maxU: number): Ranges | null {
  const s = p.tickSpacing;
  const n = w / s;
  const a = alignDown(t, s);
  // lower = a - j*s for j in [0, n-1] always contains t; pick j that puts the centre nearest to t.
  const jStar = Math.round((a - t + w / 2) / s);
  let best: Ranges | null = null;
  let bestDist = Infinity;
  for (const j of [jStar - 1, jStar, jStar + 1]) {
    if (j < 0 || j > n - 1) continue;
    let lower = a - j * s;
    let upper = lower + w;
    if (lower < minU) {
      lower = minU;
      upper = lower + w;
    }
    if (upper > maxU) {
      upper = maxU;
      lower = upper - w;
    }
    const cand: Ranges = { baseLower: lower, baseUpper: upper, ...NO_LIMIT };
    if (!checkProposal(cand, t, p).ok) continue;
    const dist = Math.abs(solidityMid(lower, upper) - t);
    if (dist < bestDist) {
      best = cand;
      bestDist = dist;
    }
  }
  return best;
}

/** One-sided limit range in the direction of momentum, near edge within maxOffset. */
function placeLimit(
  t: number,
  base: Ranges,
  side: "above" | "below",
  gap: number,
  width: number,
  p: GuardrailParams,
): Ranges | null {
  const s = p.tickSpacing;
  let lower: number;
  let upper: number;
  if (side === "above") {
    lower = alignDown(t + gap, s);
    if (lower <= t) lower += s;
    upper = lower + width;
  } else {
    upper = alignUp(t - gap, s);
    if (upper > t) upper -= s;
    lower = upper - width;
  }
  const cand: Ranges = { ...base, limitLower: lower, limitUpper: upper };
  return checkProposal(cand, t, p).ok ? cand : null;
}

/**
 * Choose ranges for the current oracle tick. Returns null only when no valid base exists at all
 * (oracle tick outside the usable tick range, where even full range cannot contain it).
 */
export function computeRanges(args: {
  oracleTick: number;
  history: readonly TickSample[];
  guardrails: GuardrailParams;
  params: PolicyParams;
}): PolicyResult | null {
  const { oracleTick: t, history, guardrails: p, params } = args;
  validateGuardrailParams(p);
  if (!Number.isInteger(t)) throw new RangeError("oracle tick must be an integer");
  const s = p.tickSpacing;
  const minU = minUsableTick(s);
  const maxU = maxUsableTick(s);
  if (t < minU || t >= maxU) return null;

  const fullRange: Ranges = { baseLower: minU, baseUpper: maxU, ...NO_LIMIT };
  const sigma = epochSigmaTicks(history, params.epochSec);
  const targetWidth = sigma === null ? params.fallbackWidth : params.k * sigma;
  const loW = alignUp(p.minWidth, s);
  // Near a tick bound the base is pinned to it, so its centre sits ~w/2 from the bound: cap w so that centre
  // can still be within maxOffset of t (the loop below then needs only a few steps).
  const hiW = Math.min(
    alignDown(p.maxWidth, s),
    maxU - minU,
    alignDown(2 * (t - minU + p.maxOffset) + s, s),
    alignDown(2 * (maxU - t + p.maxOffset) + s, s),
  );

  let base: Ranges | null = null;
  if (loW <= hiW) {
    let w = Math.min(Math.max(alignUp(Math.ceil(Number.isFinite(targetWidth) ? targetWidth : hiW), s), loW), hiW);
    // Near the tick bounds a wide base may not fit with its centre near t: shrink until it does.
    for (; w >= loW && base === null; w -= s) base = placeBase(t, w, p, minU, maxU);
  }
  const usedFull = base === null;
  if (base === null) base = fullRange;
  const baseWidth = base.baseUpper - base.baseLower;

  const momentum = momentumTicks(history, params.momentumWindow);
  let limitSide: "above" | "below" | "none" = "none";
  let ranges: Ranges = base;
  if (Math.abs(momentum) >= params.momentumMinTicks && loW <= hiW) {
    const side = momentum > 0 ? "above" : "below";
    const gap = Math.min(p.maxOffset, Math.max(0, Math.round((sigma ?? 0) * params.limitGapSigma)));
    const lw = Math.min(Math.max(alignUp(Math.ceil(baseWidth * params.limitWidthFraction), s), loW), hiW);
    const withLimit = placeLimit(t, base, side, gap, lw, p);
    if (withLimit) {
      ranges = withLimit;
      limitSide = side;
    }
  }

  const check = checkProposal(ranges, t, p);
  if (!check.ok) throw new Error(`policy bug: produced ${JSON.stringify(ranges)} failing ${check.error} at tick ${t}`);
  return {
    ranges,
    meta: { sigma, targetWidth, baseWidth, fullRange: usedFull, momentum, limitSide },
  };
}

/**
 * Whether `next` differs enough from the last submitted ranges to be worth a new signature.
 * Also true when the previous base drifted off the oracle (no longer contains it, or centre past half maxOffset),
 * so the stored proposal stays valid for the hook's checks at rebalance time.
 */
export function rangesChangedMeaningfully(
  prev: Ranges | null,
  next: Ranges,
  oracleTick: number,
  p: GuardrailParams,
  minMoveTicks: number,
): boolean {
  if (!prev) return true;
  if (hasLimit(prev) !== hasLimit(next)) return true;
  if (!checkProposal(prev, oracleTick, p).ok) return true;
  if (!isFullRange(prev.baseLower, prev.baseUpper, p.tickSpacing)) {
    if (Math.abs(solidityMid(prev.baseLower, prev.baseUpper) - oracleTick) * 2 > p.maxOffset) return true;
  }
  const edges: Array<[number, number]> = [
    [prev.baseLower, next.baseLower],
    [prev.baseUpper, next.baseUpper],
  ];
  if (hasLimit(next)) {
    edges.push([prev.limitLower, next.limitLower], [prev.limitUpper, next.limitUpper]);
  }
  return edges.some(([a, b]) => Math.abs(a - b) >= minMoveTicks);
}
