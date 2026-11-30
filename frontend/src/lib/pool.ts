"use client";
import { useQuery } from "@tanstack/react-query";
import type { Address } from "viem";
import { darwinHookAbi, darwinLensAbi, oracleAdapterAbi } from "@/abi/generated";
import { publicClient } from "./chain";
import { D, POOL_ID, strategyInfo, type StrategyInfo } from "./deployment";
import { priceFromSqrt } from "./math";

export const stateViewAbi = [
  {
    type: "function",
    name: "getSlot0",
    stateMutability: "view",
    inputs: [{ name: "poolId", type: "bytes32" }],
    outputs: [
      { name: "sqrtPriceX96", type: "uint160" },
      { name: "tick", type: "int24" },
      { name: "protocolFee", type: "uint24" },
      { name: "lpFee", type: "uint24" },
    ],
  },
] as const;

export const STATUS = ["None", "Probation", "Live", "Retired"] as const;
export type Status = (typeof STATUS)[number];

export type SleeveRaw = Awaited<ReturnType<typeof readSleeve>>;
export type ProbeRaw = Awaited<ReturnType<typeof readProbe>>;

const readSleeve = (id: number) =>
  publicClient.readContract({ address: D.lens, abi: darwinLensAbi, functionName: "sleeve", args: [POOL_ID, id] });
const readProbe = (id: number) =>
  publicClient.readContract({ address: D.lens, abi: darwinLensAbi, functionName: "probe", args: [POOL_ID, id] });

export type SleeveView = {
  id: number;
  raw: SleeveRaw;
  probe: ProbeRaw;
  info: StrategyInfo;
  status: Status;
  isPassive: boolean;
  weight: number; // fraction of the vault
  cumAlpha: number; // fraction (sum of epoch excess returns)
  value: bigint; // raw dUSDC at the oracle (or pool) price
  amount0: bigint;
  amount1: bigint;
};

export type Snapshot = {
  block: bigint;
  timestamp: number;
  state: Awaited<ReturnType<typeof readState>>;
  config: Awaited<ReturnType<typeof readConfig>>;
  oracleFresh: boolean;
  oracleSqrt: bigint | null; // null while stale (the adapter reverts)
  oraclePrice: number | null;
  answers: { eth: number; ethUpdatedAt: number; usdc: number; usdcUpdatedAt: number } | null;
  poolSqrt: bigint;
  poolTick: number;
  poolPrice: number;
  lpFee: number; // pips
  nav: bigint; // raw dUSDC
  markedAtOracle: boolean;
  sleeves: SleeveView[];
};

const readState = () =>
  publicClient.readContract({ address: D.lens, abi: darwinLensAbi, functionName: "poolState", args: [POOL_ID] });
const readConfig = () =>
  publicClient.readContract({ address: D.lens, abi: darwinLensAbi, functionName: "poolConfig", args: [POOL_ID] });

export async function fetchSnapshot(): Promise<Snapshot> {
  const [block, state, config, fresh, sqrt, answers, slot0] = await Promise.all([
    publicClient.getBlock(),
    readState(),
    readConfig(),
    publicClient.readContract({ address: D.oracle, abi: oracleAdapterAbi, functionName: "isFresh" }),
    publicClient
      .readContract({ address: D.oracle, abi: oracleAdapterAbi, functionName: "sqrtPriceX96" })
      .catch(() => null),
    publicClient
      .readContract({ address: D.oracle, abi: oracleAdapterAbi, functionName: "latestAnswers" })
      .catch(() => null),
    publicClient.readContract({ address: D.stateView as Address, abi: stateViewAbi, functionName: "getSlot0", args: [POOL_ID] }),
  ]);
  const [poolSqrt, poolTick, , lpFee] = slot0;
  const oracleSqrt = fresh && sqrt ? sqrt : null;
  const markSqrt = oracleSqrt ?? poolSqrt;
  const n = state.sleeveCount;
  const ids = Array.from({ length: n }, (_, i) => i);

  const [nav, sleeves, probes, values] = await Promise.all([
    publicClient.readContract({ address: D.hook, abi: darwinHookAbi, functionName: "navAt", args: [POOL_ID, markSqrt] }),
    Promise.all(ids.map(readSleeve)),
    Promise.all(ids.map(readProbe)),
    Promise.all(
      ids.map((i) =>
        publicClient.readContract({ address: D.hook, abi: darwinHookAbi, functionName: "sleeveValueAt", args: [POOL_ID, i, markSqrt] }),
      ),
    ),
  ]);

  // the passive expert is the lowest-id live sleeve (id 0 on this deployment)
  const passiveId = sleeves.findIndex((s) => s.status === 2);
  // a later sleeve that reuses a reference strategy is named by its id, so two curators never share a name
  const seen = new Set<string>();
  const named = (strategy: string, id: number) => {
    const base = strategyInfo(strategy, id);
    const k = strategy.toLowerCase();
    if (!seen.has(k)) return seen.add(k), base;
    return { ...base, name: `${base.name} #${id}`, short: `${base.short} #${id}` };
  };
  const views: SleeveView[] = sleeves.map((raw, id) => ({
    id,
    raw,
    probe: probes[id],
    info: named(raw.strategy, id),
    status: STATUS[raw.status] ?? "None",
    isPassive: id === passiveId,
    weight: Number(raw.weightWad) / 1e18,
    cumAlpha: Number(raw.cumAlphaWad) / 1e18,
    value: values[id][0],
    amount0: values[id][1],
    amount1: values[id][2],
  }));

  return {
    block: block.number,
    timestamp: Number(block.timestamp),
    state,
    config,
    oracleFresh: fresh,
    oracleSqrt,
    oraclePrice: oracleSqrt ? priceFromSqrt(oracleSqrt) : null,
    answers: answers
      ? {
          eth: Number(answers[0]) / 1e8,
          ethUpdatedAt: Number(answers[1]),
          usdc: Number(answers[2]) / 1e8,
          usdcUpdatedAt: Number(answers[3]),
        }
      : null,
    poolSqrt,
    poolTick,
    poolPrice: priceFromSqrt(poolSqrt),
    lpFee,
    nav,
    markedAtOracle: oracleSqrt !== null,
    sleeves: views,
  };
}

export function usePool() {
  return useQuery({ queryKey: ["pool"], queryFn: fetchSnapshot, refetchInterval: 12_000, staleTime: 6_000 });
}

/** Live sleeves first by weight (passive pinned separately), then probation, then retired. */
export function ranked(sleeves: SleeveView[]) {
  const order = (s: SleeveView) => (s.status === "Live" ? 0 : s.status === "Probation" ? 1 : 2);
  return sleeves
    .filter((s) => s.status !== "None")
    .sort((a, b) => order(a) - order(b) || b.weight - a.weight || b.cumAlpha - a.cumAlpha);
}
