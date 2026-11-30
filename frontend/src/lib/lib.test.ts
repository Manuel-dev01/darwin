import { describe, expect, it } from "vitest";
import { encodeErrorResult, ContractFunctionExecutionError, ContractFunctionRevertedError } from "viem";
import { darwinHookAbi } from "@/abi/generated";
import { priceFromSqrt, priceFromTick, probationPasses, sharesForValue, valueForShares, valueRaw, deviationBps } from "./math";
import { history, occupancyStart, probationHistory, settlements, type EventsPayload } from "./events";
import { explain } from "./wallet";
import { spp, spct, clock, feePct } from "./format";
import { offOracle } from "@/components/ui";
import type { Snapshot } from "./pool";

describe("math", () => {
  it("prices dWETH in dUSDC from sqrtPriceX96 and ticks, with decimals 18/6", () => {
    // live values read on 2026-11-30: tick -201926 and its sqrt price
    expect(priceFromSqrt(3268460418438703599724271n)).toBeCloseTo(1701.87, 1);
    expect(priceFromTick(-201926)).toBeCloseTo(1701.87, 0);
    expect(priceFromTick(0)).toBe(1e12);
  });

  it("values raw amounts in raw dUSDC", () => {
    expect(valueRaw(10n ** 18n, 0n, 2000)).toBe(2000e6);
    expect(valueRaw(0n, 5_000_000n, 2000)).toBe(5_000_000);
  });

  it("matches ShareMath, including the virtual offset and rounding down", () => {
    expect(sharesForValue(1_000_000n, 0n, 0n)).toBe(1_000_000n * 1_000_000n); // first deposit: 1e6 shares per raw unit
    const supply = 34034870546999974n, nav = 33575538090n;
    const s = sharesForValue(1_000_000n, supply, nav);
    expect(valueForShares(s, supply + s, nav + 1_000_000n)).toBeLessThanOrEqual(1_000_000n); // never round in the user's favour
  });

  it("applies the 20% probation haircut toward minus infinity", () => {
    const W = 10n ** 18n;
    expect(probationPasses(10n * W, 7n * W)).toBe(true); // 10 - 2 = 8 > 7
    expect(probationPasses(10n * W, 8n * W)).toBe(false); // 8 is not > 8
  });

  it("measures deviation in bps", () => {
    expect(deviationBps(1701.87, 1651.38)).toBeCloseTo(305.7, 0);
  });
});

describe("probation haircut on losses", () => {
  it("makes a loss bigger, never smaller", () => {
    const W = 10n ** 18n;
    // -1 with haircut is -1.2, which beats -2
    expect(probationPasses(-1n * W, -2n * W)).toBe(true);
    // -1 with haircut is -1.2, which does not beat -1.1
    expect(probationPasses(-1n * W, (-11n * W) / 10n)).toBe(false);
  });
});

describe("settlements", () => {
  const ev = (name: string, block: number, tx: string, args: Record<string, unknown>) => ({ name, block, tx, logIndex: 0, time: 1000 + block, args });
  const payload: EventsPayload = {
    updatedAt: 0,
    head: 100,
    source: "etherscan",
    events: [
      ev("EpochSettled", 10, "0xa", { epochIndex: 0, sleeveIds: [0, 1], weights: ["500000000000000000", "500000000000000000"], returnsWad: ["0", "0"], nav: "100" }),
      ev("EpochDue", 20, "0xswap", { epochIndex: 1 }),
      ev("EpochSettled", 22, "0xb", { epochIndex: 1, sleeveIds: [0, 1], weights: ["600000000000000000", "400000000000000000"], returnsWad: ["1000000000000000", "-2000000000000000"], nav: "101" }),
      ev("ReallocationStep", 23, "0xc", { epochIndex: 1, cursor: 4, done: true }),
      ev("SleeveRetired", 22, "0xb", { epochIndex: 1, sleeveId: 1, reason: 1 }),
    ],
    txs: {
      "0xb": { from: "r", to: "p", reactive: true, erc20Transfers: 0, gasUsed: "1" },
      "0xc": { from: "r", to: "p", reactive: true, erc20Transfers: 0, gasUsed: "1" },
    },
  };

  it("derives weight deltas, latency, callbacks and notes", () => {
    const [s0, s1] = settlements(payload, (id) => `S${id}`);
    expect(s0.allReactive).toBe(null); // genesis tx unknown
    expect(s1.deltas![0]).toBeCloseTo(0.1);
    expect(s1.deltas![1]).toBeCloseTo(-0.1);
    expect(s1.returns[1]).toBeCloseTo(-0.002);
    expect(s1.dueBlock).toBe(20);
    expect(s1.block - s1.dueBlock!).toBe(2);
    expect(s1.callbacks).toEqual(["0xb", "0xc"]);
    expect(s1.allClaimsOnly).toBe(true);
    expect(s1.allReactive).toBe(true);
    expect(s1.notes).toContain("S1 retired: three strategy faults");
  });

  it("does not count a swap that re-emitted the reallocation cursor as a callback", () => {
    const p: EventsPayload = {
      ...payload,
      events: [...payload.events, ev("ReallocationStep", 40, "0xswap2", { epochIndex: 1, cursor: 2, done: false })],
      txs: { ...payload.txs, "0xswap2": { from: "u", to: "router", reactive: false, erc20Transfers: 2, gasUsed: "1", swap: true } },
    };
    const s1 = settlements(p, String)[1];
    expect(s1.callbacks).toEqual(["0xb", "0xc"]);
    expect(s1.nudges).toEqual(["0xswap2"]);
    expect(s1.allReactive).toBe(true);
    expect(s1.allClaimsOnly).toBe(true);
  });

  it("does not invent weight changes when the previous settlement is not loaded", () => {
    const p: EventsPayload = { ...payload, source: "rpc", events: payload.events.filter((e) => !(e.name === "EpochSettled" && e.block === 10)) };
    const [first] = settlements(p, String);
    expect(first.epoch).toBe(1);
    expect(first.deltas).toBe(null);
    // the genesis settlement itself starts from nothing, so its deltas are known
    expect(settlements(payload, String)[0].deltas).not.toBe(null);
  });

  it("treats a missing tx check as unknown, not as a direct call", () => {
    const p: EventsPayload = { ...payload, txs: { "0xb": payload.txs["0xb"] } };
    expect(settlements(p, String)[1].allReactive).toBe(null);
  });

  it("flags a callback that moved ERC-20s", () => {
    const p = { ...payload, txs: { ...payload.txs, "0xc": { ...payload.txs["0xc"], erc20Transfers: 2 } } };
    expect(settlements(p, String)[1].allClaimsOnly).toBe(false);
  });
});

describe("explain", () => {
  it("turns the hook's custom errors into plain language", () => {
    const data = encodeErrorResult({ abi: darwinHookAbi, errorName: "NotActive" });
    const cause = new ContractFunctionRevertedError({ abi: darwinHookAbi, data, functionName: "deposit" });
    const err = new ContractFunctionExecutionError(cause, { abi: darwinHookAbi, functionName: "deposit", args: [], contractAddress: "0x0000000000000000000000000000000000000001" });
    expect(explain(err)).toMatch(/reallocating/);
  });
});

describe("format", () => {
  it("formats signed values with a real minus sign", () => {
    expect(spp(-0.012)).toBe("−1.2 pp");
    expect(spp(0.00001)).toBe("0.0 pp");
    expect(spct(0.0247)).toBe("+2.47%");
    expect(clock(3725)).toBe("1:02:05");
  });
});

describe("reused sleeve slots", () => {
  const ev = (name: string, block: number, args: Record<string, unknown>) => ({ name, block, tx: "0x" + block, logIndex: 0, time: block, args });
  const p: EventsPayload = {
    updatedAt: 0,
    head: 500,
    source: "etherscan",
    txs: {},
    events: [
      ev("SleeveRegistered", 10, { sleeveId: 5, curator: "0xold", status: 1 }),
      ev("ProbationScored", 20, { sleeveId: 5, epochIndex: 2, rWad: "0", cumVirtualWad: "1", cumPassiveWad: "0", epochs: 1 }),
      ev("SleeveRetired", 30, { sleeveId: 5, epochIndex: 3, reason: 3 }),
      ev("EpochSettled", 30, { epochIndex: 3, sleeveIds: [0, 5], weights: ["1000000000000000000", "0"], returnsWad: ["0", "0"], nav: "1" }),
      ev("SleeveRegistered", 100, { sleeveId: 5, curator: "0xnew", status: 1 }),
      ev("EpochSettled", 120, { epochIndex: 4, sleeveIds: [0, 5], weights: ["1000000000000000000", "0"], returnsWad: ["0", "0"], nav: "1" }),
    ],
  };
  it("shows only the current occupant's history", () => {
    expect(occupancyStart(p, 5)).toBe(100);
    expect(probationHistory(p, 5)).toEqual([]);
    const list = settlements(p, (id) => `S${id}`);
    expect(history(list, 5, occupancyStart(p, 5)).map((h) => h.epoch)).toEqual([4]);
  });
  it("names an earlier curator's events as such", () => {
    const list = settlements(p, (id) => `S${id}`);
    expect(list[0].notes).toContain("sleeve #5 (earlier curator) retired: curator exit");
  });
});

describe("price gate", () => {
  const snap = (pool: number, twap: number | null) => ({ oraclePrice: 1000, poolPrice: pool, twapPrice: twap, config: { maxOracleDevBps: 100 } }) as unknown as Snapshot;
  it("closes on the spot price or the 5-minute TWAP, like the contract", () => {
    expect(offOracle(snap(1005, 1004))).toBe(false);
    expect(offOracle(snap(1020, 1004))).toBe(true);
    expect(offOracle(snap(1000, 1030))).toBe(true); // spot back in range, average still out: still gated
  });
});

describe("display", () => {
  it("keeps fractional performance fees", () => {
    expect(feePct(1250)).toBe("12.5%");
    expect(feePct(40)).toBe("0.4%");
    expect(feePct(1000)).toBe("10%");
  });
  it("explains NotActive for both deposits and registrations", () => {
    const data = encodeErrorResult({ abi: darwinHookAbi, errorName: "NotActive" });
    const cause = new ContractFunctionRevertedError({ abi: darwinHookAbi, data, functionName: "registerSleeve" });
    const err = new ContractFunctionExecutionError(cause, { abi: darwinHookAbi, functionName: "registerSleeve", args: [], contractAddress: "0x0000000000000000000000000000000000000001" });
    expect(explain(err)).toMatch(/registrations reopen/);
  });
});
