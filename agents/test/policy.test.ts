import { describe, expect, it } from "vitest";
import {
  DEFAULT_GUARDRAILS,
  NO_LIMIT,
  alignDown,
  alignUp,
  checkProposal,
  computeRanges,
  defaultPolicyParams,
  epochSigmaTicks,
  floorDiv,
  maxUsableTick,
  minUsableTick,
  momentumTicks,
  rangesChangedMeaningfully,
  validateGuardrailParams,
  type GuardrailParams,
  type Ranges,
  type TickSample,
} from "../src/lib/policy.js";
import { mulberry32, standardNormal, type Rng } from "../src/lib/price.js";

const G = DEFAULT_GUARDRAILS;
const P = defaultPolicyParams(60, 300);

/** Independent restatement of the guardrail rules (not the port), used as the property oracle. */
function assertGuardrails(r: Ranges, t: number, p: GuardrailParams): void {
  const minU = minUsableTick(p.tickSpacing);
  const maxU = maxUsableTick(p.tickSpacing);
  const isFull = (lo: number, hi: number) => lo === minU && hi === maxU;
  const checkOne = (lo: number, hi: number) => {
    expect(Number.isInteger(lo) && Number.isInteger(hi)).toBe(true);
    expect(((lo % p.tickSpacing) + p.tickSpacing) % p.tickSpacing).toBe(0);
    expect(((hi % p.tickSpacing) + p.tickSpacing) % p.tickSpacing).toBe(0);
    expect(lo).toBeLessThan(hi);
    expect(lo).toBeGreaterThanOrEqual(minU);
    expect(hi).toBeLessThanOrEqual(maxU);
    if (!isFull(lo, hi)) {
      expect(hi - lo).toBeGreaterThanOrEqual(p.minWidth);
      expect(hi - lo).toBeLessThanOrEqual(p.maxWidth);
    }
  };
  checkOne(r.baseLower, r.baseUpper);
  expect(r.baseLower <= t && t < r.baseUpper).toBe(true);
  if (!isFull(r.baseLower, r.baseUpper)) {
    const mid = Math.trunc((r.baseLower + r.baseUpper) / 2);
    expect(Math.abs(mid - t)).toBeLessThanOrEqual(p.maxOffset);
  }
  if (r.limitLower !== r.limitUpper) {
    checkOne(r.limitLower, r.limitUpper);
    const above = r.limitLower > t;
    const below = r.limitUpper <= t;
    expect(above || below).toBe(true);
    const gap = above ? r.limitLower - t : t - r.limitUpper;
    expect(gap).toBeLessThanOrEqual(p.maxOffset);
  }
}

function randomHistory(rng: Rng, start: number, n: number, volPerSample: number, drift: number): TickSample[] {
  const out: TickSample[] = [];
  let tick = start;
  let t = 1_700_000_000;
  for (let i = 0; i < n; i++) {
    out.push({ t, tick: Math.round(tick) });
    tick += drift + volPerSample * standardNormal(rng);
    t += 300;
  }
  return out;
}

describe("integer helpers", () => {
  it("floorDiv rounds toward -infinity", () => {
    expect(floorDiv(7, 60)).toBe(0);
    expect(floorDiv(-1, 60)).toBe(-1);
    expect(floorDiv(-60, 60)).toBe(-1);
    expect(floorDiv(-61, 60)).toBe(-2);
    expect(floorDiv(120, 60)).toBe(2);
    expect(floorDiv(7, -2)).toBe(-4);
  });

  it("alignDown / alignUp", () => {
    expect(alignDown(-1, 60)).toBe(-60);
    expect(alignDown(-60, 60)).toBe(-60);
    expect(alignDown(59, 60)).toBe(0);
    expect(alignUp(-59, 60)).toBe(0);
    expect(alignUp(1, 60)).toBe(60);
    expect(alignUp(-61, 60)).toBe(-60);
  });

  it("usable tick bounds match TickMath.min/maxUsableTick", () => {
    expect(minUsableTick(60)).toBe(-887220);
    expect(maxUsableTick(60)).toBe(887220);
    expect(minUsableTick(1)).toBe(-887272);
    expect(minUsableTick(200)).toBe(-887200);
  });
});

describe("guardrails port", () => {
  const base: Ranges = { baseLower: -600, baseUpper: 600, ...NO_LIMIT };

  it("accepts a centred base with and without a limit", () => {
    expect(checkProposal(base, 0, G)).toEqual({ ok: true, hasLimit: false });
    expect(checkProposal({ ...base, limitLower: 60, limitUpper: 660 }, 0, G)).toEqual({ ok: true, hasLimit: true });
    expect(checkProposal({ ...base, limitLower: -660, limitUpper: 0 }, 0, G)).toEqual({ ok: true, hasLimit: true });
  });

  it("reports the same errors as Guardrails.sol", () => {
    const err = (r: Ranges, t = 0) => {
      const res = checkProposal(r, t, G);
      return res.ok ? "ok" : res.error;
    };
    expect(err({ ...base, baseUpper: -600 })).toBe("EmptyRange");
    expect(err({ ...base, baseLower: -590 })).toBe("Misaligned");
    expect(err({ ...base, baseLower: -887280 })).toBe("OutOfBounds");
    expect(err({ ...base, baseLower: -60, baseUpper: 0 }, -1)).toBe("WidthOutOfBounds");
    expect(err({ ...base, baseLower: -12000, baseUpper: 12000 })).toBe("WidthOutOfBounds");
    expect(err(base, 600)).toBe("BaseMustContainOracle");
    expect(err(base, -601)).toBe("BaseMustContainOracle");
    expect(err({ baseLower: 0, baseUpper: 6000, ...NO_LIMIT }, 0)).toBe("OffsetTooLarge");
    expect(err({ ...base, limitLower: -60, limitUpper: 600 })).toBe("LimitMustBeOneSided");
    expect(err({ ...base, limitLower: 1260, limitUpper: 1860 })).toBe("OffsetTooLarge");
    expect(err({ ...base, limitLower: 60, limitUpper: 90 })).toBe("Misaligned");
    // full range is exempt from width and offset rules
    expect(err({ baseLower: -887220, baseUpper: 887220, ...NO_LIMIT }, 500000)).toBe("ok");
  });

  it("validates guardrail params like the hook config", () => {
    expect(() => validateGuardrailParams(G)).not.toThrow();
    expect(() => validateGuardrailParams({ ...G, minWidth: 30 })).toThrow();
    expect(() => validateGuardrailParams({ ...G, maxWidth: 60 })).toThrow();
    expect(() => validateGuardrailParams({ ...G, maxOffset: 0 })).toThrow();
  });
});

describe("signals", () => {
  it("sigma is null without enough history, and scales with sqrt(epoch)", () => {
    expect(epochSigmaTicks([], 300)).toBeNull();
    expect(epochSigmaTicks([{ t: 0, tick: 0 }, { t: 300, tick: 10 }], 300)).toBeNull();
    const h: TickSample[] = [
      { t: 0, tick: 0 },
      { t: 100, tick: 10 },
      { t: 200, tick: -10 },
      { t: 300, tick: 0 },
    ];
    // changes per sqrt(100s): 1, -2, 1 -> mean 0, sample var = (1+4+1)/2 = 3
    expect(epochSigmaTicks(h, 100)).toBeCloseTo(Math.sqrt(3) * 10, 9);
    expect(epochSigmaTicks(h, 400)).toBeCloseTo(Math.sqrt(3) * 20, 9);
  });

  it("momentum is the drift over the window", () => {
    const h = [0, 5, 20, 40, 100].map((tick, i) => ({ t: i * 300, tick }));
    expect(momentumTicks(h, 3)).toBe(80);
    expect(momentumTicks(h, 10)).toBe(100);
    expect(momentumTicks(h.slice(0, 1), 3)).toBe(0);
  });
});

describe("computeRanges", () => {
  it("uses the fallback width with no history and centres on the oracle tick", () => {
    const res = computeRanges({ oracleTick: 0, history: [], guardrails: G, params: P });
    expect(res).not.toBeNull();
    expect(res?.ranges).toEqual({ baseLower: -600, baseUpper: 600, limitLower: 0, limitUpper: 0 });
    expect(res?.meta.sigma).toBeNull();
  });

  it("aligns negative oracle ticks with floor division", () => {
    const res = computeRanges({ oracleTick: -1, history: [], guardrails: G, params: P });
    expect(res?.ranges.baseLower).toBe(-600);
    expect(res?.ranges.baseUpper).toBe(600);
    const r2 = computeRanges({ oracleTick: -61, history: [], guardrails: G, params: P });
    expect(r2?.ranges).toMatchObject({ baseLower: -660, baseUpper: 540 });
  });

  it("width tracks k*sigma and clamps to [minWidth, maxWidth]", () => {
    const rng = mulberry32(21);
    const calm = randomHistory(rng, 1000, 30, 0.1, 0);
    const r1 = computeRanges({ oracleTick: 1000, history: calm, guardrails: G, params: P });
    expect(r1!.meta.baseWidth).toBe(120);
    const wild = randomHistory(rng, 1000, 30, 50000, 0);
    const r2 = computeRanges({ oracleTick: 1000, history: wild, guardrails: G, params: P });
    expect(r2!.meta.baseWidth).toBe(19980);
    const mid = randomHistory(rng, 1000, 40, 300, 0);
    const r3 = computeRanges({ oracleTick: 1000, history: mid, guardrails: G, params: P });
    const target = 4 * (r3!.meta.sigma ?? 0);
    expect(r3!.meta.baseWidth).toBeGreaterThanOrEqual(target);
    expect(r3!.meta.baseWidth).toBeLessThan(target + 60);
  });

  it("skews the limit toward momentum", () => {
    const rising = [0, 100, 200, 300, 400, 500].map((tick, i) => ({ t: i * 300, tick }));
    const up = computeRanges({ oracleTick: 500, history: rising, guardrails: G, params: P })!;
    expect(up.meta.limitSide).toBe("above");
    expect(up.ranges.limitLower).toBeGreaterThan(500);
    const falling = rising.map((s) => ({ ...s, tick: -s.tick }));
    const down = computeRanges({ oracleTick: -500, history: falling, guardrails: G, params: P })!;
    expect(down.meta.limitSide).toBe("below");
    expect(down.ranges.limitUpper).toBeLessThanOrEqual(-500);
    const flat = rising.map((s) => ({ ...s, tick: 500 + (s.t % 600 === 0 ? 10 : -10) }));
    const none = computeRanges({ oracleTick: 500, history: flat, guardrails: G, params: P })!;
    expect(none.meta.limitSide).toBe("none");
    expect(none.ranges.limitLower).toBe(none.ranges.limitUpper);
  });

  it("returns null only when the oracle tick is outside the usable range", () => {
    expect(computeRanges({ oracleTick: 887220, history: [], guardrails: G, params: P })).toBeNull();
    expect(computeRanges({ oracleTick: -887221, history: [], guardrails: G, params: P })).toBeNull();
    expect(computeRanges({ oracleTick: 887219, history: [], guardrails: G, params: P })).not.toBeNull();
    expect(computeRanges({ oracleTick: -887220, history: [], guardrails: G, params: P })).not.toBeNull();
  });

  it("property: every output satisfies the guardrails (thousands of ticks, incl. negatives and edges)", () => {
    const rng = mulberry32(1234);
    const configs: GuardrailParams[] = [
      G,
      { tickSpacing: 1, minWidth: 1, maxWidth: 500, maxOffset: 50 },
      { tickSpacing: 10, minWidth: 25, maxWidth: 4001, maxOffset: 7 },
      { tickSpacing: 200, minWidth: 200, maxWidth: 200000, maxOffset: 150 },
      { tickSpacing: 60, minWidth: 120, maxWidth: 2_000_000, maxOffset: 1200 },
    ];
    let checked = 0;
    let withLimit = 0;
    let full = 0;
    for (const g of configs) {
      const minU = minUsableTick(g.tickSpacing);
      const maxU = maxUsableTick(g.tickSpacing);
      for (let i = 0; i < 2500; i++) {
        const u = rng();
        let t: number;
        if (u < 0.1) t = minU + Math.floor(rng() * 3 * g.tickSpacing); // near the lower bound
        else if (u < 0.2) t = maxU - 1 - Math.floor(rng() * 3 * g.tickSpacing); // near the upper bound
        else if (u < 0.4) t = Math.floor(rng() * 4 * g.tickSpacing) - 2 * g.tickSpacing; // around zero
        else t = minU + Math.floor(rng() * (maxU - minU));
        const vol = [0, 1, 20, 300, 5000, 200000][Math.floor(rng() * 6)] ?? 0;
        const drift = (rng() - 0.5) * 4 * g.tickSpacing;
        const n = Math.floor(rng() * 20);
        const history = randomHistory(rng, t, n, vol, drift);
        const params = { ...defaultPolicyParams(g.tickSpacing, 300), k: 1 + rng() * 6, limitGapSigma: rng() * 3 };
        const res = computeRanges({ oracleTick: t, history, guardrails: g, params });
        expect(res).not.toBeNull();
        assertGuardrails(res!.ranges, t, g);
        expect(checkProposal(res!.ranges, t, g).ok).toBe(true);
        checked++;
        if (res!.ranges.limitLower !== res!.ranges.limitUpper) withLimit++;
        if (res!.meta.fullRange) full++;
      }
    }
    expect(checked).toBe(12500);
    expect(withLimit).toBeGreaterThan(1000); // the limit path is actually exercised
    expect(full).toBeLessThan(checked / 4);
  }, 120_000);
});

describe("rangesChangedMeaningfully", () => {
  const r: Ranges = { baseLower: -600, baseUpper: 600, ...NO_LIMIT };

  it("is true with no previous submission", () => {
    expect(rangesChangedMeaningfully(null, r, 0, G, 120)).toBe(true);
  });

  it("ignores small edge moves and reacts to large ones", () => {
    expect(rangesChangedMeaningfully(r, { ...r, baseLower: -660, baseUpper: 540 }, 0, G, 120)).toBe(false);
    expect(rangesChangedMeaningfully(r, { ...r, baseLower: -720 }, 0, G, 120)).toBe(true);
  });

  it("reacts to a limit appearing or disappearing", () => {
    expect(rangesChangedMeaningfully(r, { ...r, limitLower: 60, limitUpper: 660 }, 0, G, 120)).toBe(true);
    expect(rangesChangedMeaningfully({ ...r, limitLower: 60, limitUpper: 660 }, r, 0, G, 120)).toBe(true);
  });

  it("reacts when the previous base no longer passes or has drifted off-centre", () => {
    expect(rangesChangedMeaningfully(r, r, 600, G, 120)).toBe(true); // no longer contains the oracle tick
    expect(rangesChangedMeaningfully(r, r, 599, G, 120)).toBe(false); // centre 599 away <= maxOffset/2
    const wide: Ranges = { baseLower: -6000, baseUpper: 6000, ...NO_LIMIT };
    expect(rangesChangedMeaningfully(wide, wide, 600, G, 120)).toBe(false);
    expect(rangesChangedMeaningfully(wide, wide, 601, G, 120)).toBe(true); // centre drifted past maxOffset/2
    expect(rangesChangedMeaningfully(wide, wide, 1201, G, 120)).toBe(true); // would revert OffsetTooLarge
  });
});
