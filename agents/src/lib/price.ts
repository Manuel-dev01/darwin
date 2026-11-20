/**
 * Pure price math for the Darwin agents. Everything that touches on-chain values is exact bigint arithmetic;
 * floating point is only used for sampling trade sizes and for human-readable logging.
 */
import { encodeAbiParameters, getAddress, keccak256, type Address, type Hex } from "viem";

export const Q96 = 1n << 96n;
export const Q192 = 1n << 192n;
export const BPS = 10_000n;

export const MIN_TICK = -887272;
export const MAX_TICK = 887272;
/** TickMath.MIN_SQRT_PRICE / MAX_SQRT_PRICE (v4-core). */
export const MIN_SQRT_PRICE = 4295128739n;
export const MAX_SQRT_PRICE = 1461446703485210103287273052203988822378723970342n;

const MAX_UINT256 = (1n << 256n) - 1n;

// ---------------------------------------------------------------------------------------------------------------
// Integer helpers
// ---------------------------------------------------------------------------------------------------------------

/** floor(sqrt(n)) for n >= 0. */
export function isqrt(n: bigint): bigint {
  if (n < 0n) throw new RangeError("isqrt of negative");
  if (n < 2n) return n;
  let x = 1n << (BigInt(n.toString(2).length + 1) >> 1n);
  for (;;) {
    const y = (x + n / x) >> 1n;
    if (y >= x) return x;
    x = y;
  }
}

/** ceil(sqrt(n)) for n >= 0. */
export function isqrtCeil(n: bigint): bigint {
  const r = isqrt(n);
  return r * r === n ? r : r + 1n;
}

export function ceilDiv(a: bigint, b: bigint): bigint {
  if (a < 0n || b <= 0n) throw new RangeError("ceilDiv expects a >= 0, b > 0");
  return a === 0n ? 0n : (a - 1n) / b + 1n;
}

function absBig(x: bigint): bigint {
  return x < 0n ? -x : x;
}

// ---------------------------------------------------------------------------------------------------------------
// TickMath (exact port of v4-core TickMath.getSqrtPriceAtTick; getTickAtSqrtPrice by exact binary search)
// ---------------------------------------------------------------------------------------------------------------

const TICK_FACTORS: ReadonlyArray<readonly [number, bigint]> = [
  [0x2, 0xfff97272373d413259a46990580e213an],
  [0x4, 0xfff2e50f5f656932ef12357cf3c7fdccn],
  [0x8, 0xffe5caca7e10e4e61c3624eaa0941cd0n],
  [0x10, 0xffcb9843d60f6159c9db58835c926644n],
  [0x20, 0xff973b41fa98c081472e6896dfb254c0n],
  [0x40, 0xff2ea16466c96a3843ec78b326b52861n],
  [0x80, 0xfe5dee046a99a2a811c461f1969c3053n],
  [0x100, 0xfcbe86c7900a88aedcffc83b479aa3a4n],
  [0x200, 0xf987a7253ac413176f2b074cf7815e54n],
  [0x400, 0xf3392b0822b70005940c7a398e4b70f3n],
  [0x800, 0xe7159475a2c29b7443b29c7fa6e889d9n],
  [0x1000, 0xd097f3bdfd2022b8845ad8f792aa5825n],
  [0x2000, 0xa9f746462d870fdf8a65dc1f90e061e5n],
  [0x4000, 0x70d869a156d2a1b890bb3df62baf32f7n],
  [0x8000, 0x31be135f97d08fd981231505542fcfa6n],
  [0x10000, 0x9aa508b5b7a84e1c677de54f3e99bc9n],
  [0x20000, 0x5d6af8dedb81196699c329225ee604n],
  [0x40000, 0x2216e584f5fa1ea926041bedfe98n],
  [0x80000, 0x48a170391f7dc42444e8fa2n],
];

/** sqrt(1.0001^tick) * 2^96, bit-exact with v4-core TickMath.getSqrtPriceAtTick. */
export function getSqrtPriceAtTick(tick: number): bigint {
  if (!Number.isInteger(tick) || tick < MIN_TICK || tick > MAX_TICK) throw new RangeError(`invalid tick ${tick}`);
  const absTick = Math.abs(tick);
  let price = (absTick & 0x1) !== 0 ? 0xfffcb933bd6fad37aa2d162d1a594001n : 1n << 128n;
  for (const [bit, factor] of TICK_FACTORS) {
    if ((absTick & bit) !== 0) price = (price * factor) >> 128n;
  }
  if (tick > 0) price = MAX_UINT256 / price;
  return (price >> 32n) + (price % (1n << 32n) === 0n ? 0n : 1n);
}

/** Greatest tick such that getSqrtPriceAtTick(tick) <= sqrtPriceX96 (same contract as v4-core getTickAtSqrtPrice). */
export function getTickAtSqrtPrice(sqrtPriceX96: bigint): number {
  if (sqrtPriceX96 < MIN_SQRT_PRICE || sqrtPriceX96 >= MAX_SQRT_PRICE) {
    throw new RangeError(`sqrtPriceX96 out of range: ${sqrtPriceX96}`);
  }
  let lo = MIN_TICK; // invariant: getSqrtPriceAtTick(lo) <= sqrtPriceX96
  let hi = MAX_TICK; // invariant: getSqrtPriceAtTick(hi) > sqrtPriceX96 (MAX_SQRT_PRICE > any valid input)
  while (hi - lo > 1) {
    const mid = lo + Math.floor((hi - lo) / 2);
    if (getSqrtPriceAtTick(mid) <= sqrtPriceX96) lo = mid;
    else hi = mid;
  }
  return lo;
}

// ---------------------------------------------------------------------------------------------------------------
// Price conversions. "Price" is token1 per token0 in raw (smallest-unit) terms, like the pool's sqrtPriceX96.
// ---------------------------------------------------------------------------------------------------------------

/** Exact raw price as a Q192 fixed-point number: price = sqrtPriceX96^2 / 2^192. */
export function sqrtPriceX96ToPriceX192(sqrtPriceX96: bigint): bigint {
  return sqrtPriceX96 * sqrtPriceX96;
}

/** Raw price as a rational number: price = num / den, exactly. */
export function sqrtPriceX96ToRatio(sqrtPriceX96: bigint): { num: bigint; den: bigint } {
  return { num: sqrtPriceX96 * sqrtPriceX96, den: Q192 };
}

/** floor(sqrt(num/den) * 2^96): the sqrtPriceX96 of raw price num/den, rounded down. */
export function priceToSqrtPriceX96(num: bigint, den: bigint): bigint {
  if (num < 0n || den <= 0n) throw new RangeError("price must be non-negative with positive denominator");
  // isqrt(floor(x)) == floor(sqrt(x)) for x >= 0, so a single floor division is exact.
  return isqrt((num * Q192) / den);
}

/**
 * Human price (token1 per token0, decimal-adjusted) scaled by 10^precision, rounded down.
 * humanPrice = sqrtP^2 / 2^192 * 10^(decimals0 - decimals1)
 */
export function sqrtPriceX96ToScaledPrice(
  sqrtPriceX96: bigint,
  decimals0: number,
  decimals1: number,
  precision = 18,
): bigint {
  const shift = decimals0 - decimals1 + precision;
  const num = sqrtPriceX96 * sqrtPriceX96;
  if (shift >= 0) return (num * 10n ** BigInt(shift)) / Q192;
  return num / (Q192 * 10n ** BigInt(-shift));
}

/** Inverse of sqrtPriceX96ToScaledPrice (rounded down). */
export function scaledPriceToSqrtPriceX96(
  scaledPrice: bigint,
  decimals0: number,
  decimals1: number,
  precision = 18,
): bigint {
  const shift = decimals0 - decimals1 + precision;
  if (shift >= 0) return priceToSqrtPriceX96(scaledPrice, 10n ** BigInt(shift));
  return priceToSqrtPriceX96(scaledPrice * 10n ** BigInt(-shift), 1n);
}

/** Lossy float view of the human price, for logs only. */
export function sqrtPriceX96ToNumber(sqrtPriceX96: bigint, decimals0 = 0, decimals1 = 0): number {
  const scaled = sqrtPriceX96ToScaledPrice(sqrtPriceX96, decimals0, decimals1, 18);
  return Number(scaled) / 1e18;
}

/** amount0 * price, rounded down (same as PriceMath.token0InToken1). */
export function token0ToToken1(amount0: bigint, sqrtPriceX96: bigint): bigint {
  return (amount0 * sqrtPriceX96 * sqrtPriceX96) / Q192;
}

// ---------------------------------------------------------------------------------------------------------------
// Deviation and price limits
// ---------------------------------------------------------------------------------------------------------------

/** |price(a) - price(b)| / price(b) in bps, rounded down. Compares prices (squared), not sqrt prices. */
export function deviationBps(sqrtA: bigint, sqrtB: bigint): bigint {
  if (sqrtB <= 0n) throw new RangeError("reference sqrt price must be positive");
  const pa = sqrtA * sqrtA;
  const pb = sqrtB * sqrtB;
  return (absBig(pa - pb) * BPS) / pb;
}

/** Signed deviation of a vs b in bps (positive when a > b), truncated toward zero. */
export function signedDeviationBps(sqrtA: bigint, sqrtB: bigint): bigint {
  const d = deviationBps(sqrtA, sqrtB);
  return sqrtA >= sqrtB ? d : -d;
}

function clampSqrtPrice(s: bigint): bigint {
  if (s <= MIN_SQRT_PRICE) return MIN_SQRT_PRICE + 1n;
  if (s >= MAX_SQRT_PRICE) return MAX_SQRT_PRICE - 1n;
  return s;
}

/**
 * The sqrt price limit for a push of at most `maxBps` away from `refSqrt`.
 * up:   largest s with s^2 <= ref^2 * (1 + maxBps/1e4)
 * down: smallest s with s^2 >= ref^2 * (1 - maxBps/1e4)
 * Both stay inside the band, so a swap that stops at the limit never pushes the price further than maxBps.
 */
export function pushLimitSqrtPrice(refSqrt: bigint, maxBps: bigint, up: boolean): bigint {
  if (maxBps < 0n || maxBps >= BPS) throw new RangeError("maxBps must be in [0, 10000)");
  const p = refSqrt * refSqrt;
  const raw = up ? isqrt((p * (BPS + maxBps)) / BPS) : isqrtCeil(ceilDiv(p * (BPS - maxBps), BPS));
  return clampSqrtPrice(raw);
}

// ---------------------------------------------------------------------------------------------------------------
// Direction logic
// ---------------------------------------------------------------------------------------------------------------

/** Selling token0 (zeroForOne) lowers the price; buying token0 raises it. */
export function zeroForOneToward(poolSqrt: bigint, targetSqrt: bigint): boolean {
  return poolSqrt > targetSqrt;
}

/** A price limit is usable only if it lies strictly on the swap's side of the current price. */
export function limitIsReachable(poolSqrt: bigint, limitSqrt: bigint, zeroForOne: boolean): boolean {
  return zeroForOne ? limitSqrt < poolSqrt : limitSqrt > poolSqrt;
}

export interface ArbPlan {
  zeroForOne: boolean;
  sqrtPriceLimitX96: bigint;
  deviationBps: bigint;
}

/** Arbitrage toward the oracle when the pool is more than `thresholdBps` away. Returns null otherwise. */
export function planArb(poolSqrt: bigint, oracleSqrt: bigint, thresholdBps: bigint): ArbPlan | null {
  const dev = deviationBps(poolSqrt, oracleSqrt);
  if (dev <= thresholdBps) return null;
  const zeroForOne = zeroForOneToward(poolSqrt, oracleSqrt);
  return { zeroForOne, sqrtPriceLimitX96: oracleSqrt, deviationBps: dev };
}

// ---------------------------------------------------------------------------------------------------------------
// Randomness
// ---------------------------------------------------------------------------------------------------------------

export type Rng = () => number; // uniform in [0, 1)

/** Small seeded PRNG (mulberry32) for reproducible tests and simulations. */
export function mulberry32(seed: number): Rng {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/** Standard normal via Box-Muller. */
export function standardNormal(rng: Rng): number {
  const u1 = 1 - rng(); // (0, 1]
  const u2 = rng();
  return Math.sqrt(-2 * Math.log(u1)) * Math.cos(2 * Math.PI * u2);
}

/** Lognormal sample with the given median (exp(mu)) and sigma, as an integer in [1, max]. */
export function sampleLogNormal(rng: Rng, median: bigint, sigma: number, max: bigint): bigint {
  if (median <= 0n || max <= 0n) throw new RangeError("median and max must be positive");
  const x = Number(median) * Math.exp(sigma * standardNormal(rng));
  let v = Number.isFinite(x) ? BigInt(Math.floor(Math.min(x, Number(max)))) : max;
  if (v > max) v = max;
  if (v < 1n) v = 1n;
  return v;
}

export interface NoisePlan {
  zeroForOne: boolean;
  /** Size in token0 raw units (converted to token1 at the oracle price when buying token0). */
  amount0: bigint;
  sqrtPriceLimitX96: bigint;
}

/**
 * A random-direction noise trade whose price limit keeps the pool within `maxNoiseBps` of the oracle.
 * Returns null when the pool is already at or beyond the band edge in the chosen direction.
 */
export function planNoise(args: {
  rng: Rng;
  poolSqrt: bigint;
  oracleSqrt: bigint;
  maxNoiseBps: bigint;
  median0: bigint;
  sigma: number;
  max0: bigint;
}): NoisePlan | null {
  const zeroForOne = args.rng() < 0.5;
  const amount0 = sampleLogNormal(args.rng, args.median0, args.sigma, args.max0);
  const sqrtPriceLimitX96 = pushLimitSqrtPrice(args.oracleSqrt, args.maxNoiseBps, !zeroForOne);
  if (!limitIsReachable(args.poolSqrt, sqrtPriceLimitX96, zeroForOne)) return null;
  return { zeroForOne, amount0, sqrtPriceLimitX96 };
}

// ---------------------------------------------------------------------------------------------------------------
// Pool key / id
// ---------------------------------------------------------------------------------------------------------------

export interface PoolKey {
  currency0: Address;
  currency1: Address;
  fee: number;
  tickSpacing: number;
  hooks: Address;
}

/** v4 PoolId = keccak256(abi.encode(PoolKey)). */
export function computePoolId(key: PoolKey): Hex {
  if (BigInt(key.currency0) >= BigInt(key.currency1)) throw new Error("currency0 must sort below currency1");
  return keccak256(
    encodeAbiParameters(
      [
        { type: "address" },
        { type: "address" },
        { type: "uint24" },
        { type: "int24" },
        { type: "address" },
      ],
      [getAddress(key.currency0), getAddress(key.currency1), key.fee, key.tickSpacing, getAddress(key.hooks)],
    ),
  );
}
