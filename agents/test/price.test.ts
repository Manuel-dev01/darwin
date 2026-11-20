import { describe, expect, it } from "vitest";
import { encodeAbiParameters, keccak256 } from "viem";
import {
  MAX_SQRT_PRICE,
  MAX_TICK,
  MIN_SQRT_PRICE,
  MIN_TICK,
  Q192,
  Q96,
  computePoolId,
  deviationBps,
  getSqrtPriceAtTick,
  getTickAtSqrtPrice,
  isqrt,
  isqrtCeil,
  limitIsReachable,
  mulberry32,
  planArb,
  planNoise,
  priceToSqrtPriceX96,
  pushLimitSqrtPrice,
  sampleLogNormal,
  scaledPriceToSqrtPriceX96,
  signedDeviationBps,
  sqrtPriceX96ToPriceX192,
  sqrtPriceX96ToRatio,
  sqrtPriceX96ToScaledPrice,
  standardNormal,
  token0ToToken1,
  zeroForOneToward,
  type PoolKey,
} from "../src/lib/price.js";

// Generated with forge from v4-core TickMath.
const SQRT_AT_TICK: Array<[number, bigint]> = [
  [-887272, 4295128739n],
  [-887271, 4295343490n],
  [-600000, 7425001144658883n],
  [-123457, 165264252615926671563306413n],
  [-61, 78986896798918269864234038184n],
  [-1, 79224201403219477170569942574n],
  [0, 79228162514264337593543950336n],
  [1, 79232123823359799118286999568n],
  [60, 79466191966197645195421774833n],
  [99999, 11754975092434429668760987098062n],
  [500001, 5697974653862357356271586713462292044632n],
  [887272, 1461446703485210103287273052203988822378723970342n],
];
const TICK_AT_SQRT: Array<[bigint, number]> = [
  [4295128739n, -887272],
  [79228162514264337593543950336n, 0],
  [79228162514264337593543950335n, -1],
  [1461446703485210103287273052203988822378723970341n, 887271],
  [3543191142285914205922034323214n, 76012],
];

function randBig(rng: () => number, bits: number): bigint {
  let v = 0n;
  for (let i = 0; i < bits; i += 16) v = (v << 16n) | BigInt(Math.floor(rng() * 65536));
  return v & ((1n << BigInt(bits)) - 1n);
}

function randSqrt(rng: () => number): bigint {
  const t = Math.floor(rng() * (MAX_TICK - MIN_TICK)) + MIN_TICK;
  return getSqrtPriceAtTick(Math.min(t, MAX_TICK - 1)) + BigInt(Math.floor(rng() * 1000));
}

/** Sqrt prices well inside the valid range so +/- 5% pushes stay in range. */
function midSqrt(rng: () => number): bigint {
  const t = Math.floor(rng() * 1_600_000) - 800_000;
  return getSqrtPriceAtTick(t) + BigInt(Math.floor(rng() * 1000));
}

describe("isqrt", () => {
  it("is exact floor/ceil sqrt", () => {
    const rng = mulberry32(1);
    for (const n of [0n, 1n, 2n, 3n, 4n, 15n, 16n, 17n, (1n << 255n) - 1n]) {
      const r = isqrt(n);
      expect(r * r <= n && (r + 1n) * (r + 1n) > n).toBe(true);
    }
    for (let i = 0; i < 2000; i++) {
      const n = randBig(rng, 1 + Math.floor(rng() * 320));
      const r = isqrt(n);
      expect(r * r <= n).toBe(true);
      expect((r + 1n) * (r + 1n) > n).toBe(true);
      const c = isqrtCeil(n);
      expect(c * c >= n).toBe(true);
      expect(c === 0n || (c - 1n) * (c - 1n) < n).toBe(true);
    }
  });
});

describe("TickMath port", () => {
  it("matches Solidity getSqrtPriceAtTick vectors", () => {
    for (const [t, s] of SQRT_AT_TICK) expect(getSqrtPriceAtTick(t)).toBe(s);
    expect(getSqrtPriceAtTick(MIN_TICK)).toBe(MIN_SQRT_PRICE);
    expect(getSqrtPriceAtTick(MAX_TICK)).toBe(MAX_SQRT_PRICE);
  });

  it("matches Solidity getTickAtSqrtPrice vectors", () => {
    for (const [s, t] of TICK_AT_SQRT) expect(getTickAtSqrtPrice(s)).toBe(t);
  });

  it("each power-of-two tick tracks 1.0001^(t/2) (catches constant typos)", () => {
    for (let k = 0; k < 20; k++) {
      const t = 2 ** k;
      for (const tick of [t, -t]) {
        const exact = getSqrtPriceAtTick(tick);
        const approx = Math.exp((tick / 2) * Math.log(1.0001)) * 2 ** 96;
        expect(Math.abs(Number(exact) / approx - 1)).toBeLessThan(1e-9);
      }
    }
  });

  it("round-trips and is monotone", () => {
    const rng = mulberry32(2);
    for (let i = 0; i < 3000; i++) {
      const t = Math.floor(rng() * (MAX_TICK - MIN_TICK)) + MIN_TICK; // [MIN_TICK, MAX_TICK)
      const s = getSqrtPriceAtTick(t);
      expect(getTickAtSqrtPrice(s)).toBe(t);
      const next = getSqrtPriceAtTick(t + 1);
      expect(next > s).toBe(true);
      expect(getTickAtSqrtPrice(next - 1n)).toBe(t);
    }
  });

  it("rejects out-of-range inputs", () => {
    expect(() => getSqrtPriceAtTick(MAX_TICK + 1)).toThrow();
    expect(() => getTickAtSqrtPrice(MIN_SQRT_PRICE - 1n)).toThrow();
    expect(() => getTickAtSqrtPrice(MAX_SQRT_PRICE)).toThrow();
  });
});

describe("price conversions", () => {
  it("price 1 is Q96", () => {
    expect(sqrtPriceX96ToPriceX192(Q96)).toBe(Q192);
    expect(priceToSqrtPriceX96(1n, 1n)).toBe(Q96);
    expect(priceToSqrtPriceX96(4n, 1n)).toBe(2n * Q96);
    expect(priceToSqrtPriceX96(1n, 4n)).toBe(Q96 / 2n);
  });

  it("ratio round-trips exactly and price->sqrt is floor", () => {
    const rng = mulberry32(3);
    for (let i = 0; i < 2000; i++) {
      const s = randSqrt(rng);
      const { num, den } = sqrtPriceX96ToRatio(s);
      expect(priceToSqrtPriceX96(num, den)).toBe(s);
      const n = randBig(rng, 80) + 1n;
      const d = randBig(rng, 80) + 1n;
      const r = priceToSqrtPriceX96(n, d);
      expect(r * r * d <= n * Q192).toBe(true);
      expect((r + 1n) * (r + 1n) * d > n * Q192).toBe(true);
    }
  });

  it("decimal-adjusted price: 3000 USDC per WETH (token0 WETH 18, token1 USDC 6)", () => {
    const scaled = 3000n * 10n ** 18n;
    const s = scaledPriceToSqrtPriceX96(scaled, 18, 6);
    const back = sqrtPriceX96ToScaledPrice(s, 18, 6);
    expect(back <= scaled).toBe(true);
    expect(scaled - back < 10n ** 9n).toBe(true); // < 1e-9 relative error
    // raw price = 3000e6 / 1e18
    expect(priceToSqrtPriceX96(3000n * 10n ** 6n, 10n ** 18n)).toBe(s);
    // inverse orientation (token0 USDC 6, token1 WETH 18) uses the negative-shift path
    const target = 10n ** 18n / 3000n;
    const inv = scaledPriceToSqrtPriceX96(target, 6, 18);
    const invBack = sqrtPriceX96ToScaledPrice(inv, 6, 18);
    expect(invBack <= target).toBe(true);
    expect(target - invBack <= 1n).toBe(true);
  });

  it("token0ToToken1 is amount * price, floored", () => {
    expect(token0ToToken1(10n ** 18n, Q96)).toBe(10n ** 18n);
    expect(token0ToToken1(10n, 2n * Q96)).toBe(40n);
    expect(token0ToToken1(3n, Q96 / 2n)).toBe(0n); // 0.75 -> 0
  });
});

describe("deviation and limits", () => {
  it("deviationBps compares prices, not sqrt prices", () => {
    expect(deviationBps(Q96, Q96)).toBe(0n);
    expect(deviationBps(2n * Q96, Q96)).toBe(30000n); // price 4x
    expect(deviationBps(Q96, 2n * Q96)).toBe(7500n); // price 1/4
    expect(signedDeviationBps(Q96, 2n * Q96)).toBe(-7500n);
    const s10 = pushLimitSqrtPrice(Q96, 10n, true);
    expect(deviationBps(s10, Q96)).toBe(9n); // just under 10 bps, floored
    expect(deviationBps(s10 + 1n, Q96)).toBe(10n);
  });

  it("push limits are the tightest sqrt prices inside the band", () => {
    const rng = mulberry32(4);
    for (let i = 0; i < 2000; i++) {
      const ref = midSqrt(rng);
      const bps = BigInt(Math.floor(rng() * 500));
      const p = ref * ref;
      const up = pushLimitSqrtPrice(ref, bps, true);
      const down = pushLimitSqrtPrice(ref, bps, false);
      expect(up * up * 10000n <= p * (10000n + bps)).toBe(true);
      expect((up + 1n) * (up + 1n) * 10000n > p * (10000n + bps)).toBe(true);
      expect(down * down * 10000n >= p * (10000n - bps)).toBe(true);
      expect((down - 1n) * (down - 1n) * 10000n < p * (10000n - bps)).toBe(true);
      expect(deviationBps(up, ref) <= bps).toBe(true);
      expect(deviationBps(down, ref) <= bps).toBe(true);
    }
  });

  it("limits are clamped inside (MIN_SQRT_PRICE, MAX_SQRT_PRICE)", () => {
    expect(pushLimitSqrtPrice(MIN_SQRT_PRICE, 100n, false)).toBe(MIN_SQRT_PRICE + 1n);
    expect(pushLimitSqrtPrice(MAX_SQRT_PRICE - 1n, 100n, true)).toBe(MAX_SQRT_PRICE - 1n);
  });
});

describe("direction logic", () => {
  it("sells token0 when the pool price is above the target", () => {
    expect(zeroForOneToward(2n * Q96, Q96)).toBe(true);
    expect(zeroForOneToward(Q96, 2n * Q96)).toBe(false);
    expect(limitIsReachable(Q96, Q96 - 1n, true)).toBe(true);
    expect(limitIsReachable(Q96, Q96, true)).toBe(false);
    expect(limitIsReachable(Q96, Q96 + 1n, false)).toBe(true);
  });

  it("planArb only fires above threshold and targets the oracle", () => {
    const oracle = Q96;
    expect(planArb(oracle, oracle, 10n)).toBeNull();
    expect(planArb(pushLimitSqrtPrice(oracle, 10n, true), oracle, 10n)).toBeNull();
    const high = pushLimitSqrtPrice(oracle, 50n, true);
    expect(planArb(high, oracle, 10n)).toMatchObject({ zeroForOne: true, sqrtPriceLimitX96: oracle });
    const low = pushLimitSqrtPrice(oracle, 50n, false);
    expect(planArb(low, oracle, 10n)).toMatchObject({ zeroForOne: false, sqrtPriceLimitX96: oracle });
  });
});

describe("randomness", () => {
  it("mulberry32 is deterministic and in [0,1)", () => {
    const a = mulberry32(42);
    const b = mulberry32(42);
    for (let i = 0; i < 1000; i++) {
      const x = a();
      expect(x).toBe(b());
      expect(x >= 0 && x < 1).toBe(true);
    }
  });

  it("standardNormal has mean ~0 and sd ~1", () => {
    const rng = mulberry32(7);
    const n = 50000;
    let s = 0;
    let s2 = 0;
    for (let i = 0; i < n; i++) {
      const z = standardNormal(rng);
      s += z;
      s2 += z * z;
    }
    const mean = s / n;
    expect(Math.abs(mean)).toBeLessThan(0.02);
    expect(Math.abs(Math.sqrt(s2 / n - mean * mean) - 1)).toBeLessThan(0.02);
  });

  it("lognormal has the requested median and respects bounds", () => {
    const rng = mulberry32(9);
    const median = 10n ** 15n;
    const max = 20n * median;
    const xs: bigint[] = [];
    for (let i = 0; i < 20001; i++) {
      const v = sampleLogNormal(rng, median, 1.0, max);
      expect(v >= 1n && v <= max).toBe(true);
      xs.push(v);
    }
    xs.sort((x, y) => (x < y ? -1 : x > y ? 1 : 0));
    const m = Number(xs[10000]) / Number(median);
    expect(m).toBeGreaterThan(0.95);
    expect(m).toBeLessThan(1.05);
    // sigma ~ 1: the 84th percentile sits near e * median
    const p84 = Number(xs[Math.floor(0.8413 * 20000)]) / Number(median);
    expect(p84).toBeGreaterThan(2.5);
    expect(p84).toBeLessThan(2.95);
  });

  it("same seed gives the same lognormal sequence", () => {
    const a = mulberry32(5);
    const b = mulberry32(5);
    for (let i = 0; i < 100; i++) {
      expect(sampleLogNormal(a, 1000n, 1, 10n ** 9n)).toBe(sampleLogNormal(b, 1000n, 1, 10n ** 9n));
    }
  });
});

describe("planNoise", () => {
  it("never targets beyond maxNoiseBps from the oracle", () => {
    const rng = mulberry32(11);
    let planned = 0;
    for (let i = 0; i < 3000; i++) {
      const oracle = midSqrt(rng);
      const offset = BigInt(Math.floor(rng() * 60));
      const pool = pushLimitSqrtPrice(oracle, offset, rng() < 0.5);
      const plan = planNoise({
        rng,
        poolSqrt: pool,
        oracleSqrt: oracle,
        maxNoiseBps: 30n,
        median0: 1000n,
        sigma: 1,
        max0: 20000n,
      });
      if (!plan) continue;
      planned++;
      expect(deviationBps(plan.sqrtPriceLimitX96, oracle) <= 30n).toBe(true);
      expect(limitIsReachable(pool, plan.sqrtPriceLimitX96, plan.zeroForOne)).toBe(true);
      expect(plan.zeroForOne ? plan.sqrtPriceLimitX96 < oracle : plan.sqrtPriceLimitX96 > oracle).toBe(true);
      expect(plan.amount0 >= 1n && plan.amount0 <= 20000n).toBe(true);
    }
    expect(planned).toBeGreaterThan(1000);
  });

  it("returns null when the pool is already past the band edge in the chosen direction", () => {
    const oracle = Q96;
    const farAbove = pushLimitSqrtPrice(oracle, 100n, true);
    // first draw >= 0.5 -> buy token0 (price up), but the pool is already above +30 bps
    const seq = [0.9, 0.3, 0.6];
    let i = 0;
    const rng = () => seq[i++ % seq.length] ?? 0.5;
    const plan = planNoise({
      rng,
      poolSqrt: farAbove,
      oracleSqrt: oracle,
      maxNoiseBps: 30n,
      median0: 1000n,
      sigma: 1,
      max0: 10n ** 6n,
    });
    expect(plan).toBeNull();
  });
});

describe("computePoolId", () => {
  const key: PoolKey = {
    currency0: "0x1111111111111111111111111111111111111111",
    currency1: "0x2222222222222222222222222222222222222222",
    fee: 0x800000,
    tickSpacing: 60,
    hooks: "0x3333333333333333333333333333333333333333",
  };

  it("matches PoolIdLibrary.toId (forge vector) and a manual keccak(abi.encode(key))", () => {
    const id = computePoolId(key);
    expect(id).toBe("0x4ac6664e02ef052115118798d9cd3d912b42c991fd3dd4c8b44533eb39d953b1");
    const manual = keccak256(
      encodeAbiParameters(
        [{ type: "address" }, { type: "address" }, { type: "uint24" }, { type: "int24" }, { type: "address" }],
        [key.currency0, key.currency1, key.fee, key.tickSpacing, key.hooks],
      ),
    );
    expect(id).toBe(manual);
  });

  it("is stable across address casing and rejects unsorted currencies", () => {
    const lower: PoolKey = { ...key, hooks: "0xabcdefabcdefabcdefabcdefabcdefabcdefabcd" };
    const upper: PoolKey = { ...key, hooks: "0xABCDEFABCDEFABCDEFABCDEFABCDEFABCDEFABCD" };
    expect(computePoolId(lower)).toBe(computePoolId(upper));
    expect(() => computePoolId({ ...key, currency0: key.currency1, currency1: key.currency0 })).toThrow();
  });
});
