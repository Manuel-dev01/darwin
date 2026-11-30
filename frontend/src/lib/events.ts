"use client";
import { useQuery } from "@tanstack/react-query";

export type TxInfo = { from: string; to: string | null; reactive: boolean; erc20Transfers: number; gasUsed: string };
export type Ev = { name: string; args: Record<string, unknown>; block: number; time: number | null; tx: string; logIndex: number };
export type EventsPayload = { updatedAt: number; head: number; source: "etherscan" | "rpc"; events: Ev[]; txs: Record<string, TxInfo> };

export function useEvents() {
  return useQuery({
    queryKey: ["events"],
    queryFn: async (): Promise<EventsPayload> => {
      const r = await fetch("/api/events");
      const j = await r.json();
      if (!r.ok) throw new Error(j.error ?? `HTTP ${r.status}`);
      return j;
    },
    refetchInterval: 30_000,
    staleTime: 15_000,
  });
}

const feeUsd = (raw: unknown) => (Number(raw) < 100 ? "<$0.0001" : "$" + (Number(raw) / 1e6).toFixed(Number(raw) < 10_000 ? 4 : 2));

const RETIRE_REASON: Record<number, string> = { 1: "three strategy faults", 2: "probation expired", 3: "curator exit" };

export type Settlement = {
  epoch: number;
  block: number;
  time: number | null;
  tx: string;
  nav: bigint;
  weights: Record<number, number>;
  returns: Record<number, number>; // fraction
  deltas: Record<number, number>; // weight change vs the previous settlement
  dueBlock: number | null;
  dueTx: string | null;
  callbacks: string[]; // settle + reallocation txs, in order
  notes: string[];
  info: TxInfo | undefined; // of the settle tx
  allClaimsOnly: boolean | null; // every callback tx without an ERC-20 transfer (null = unknown)
  allReactive: boolean | null;
};

export function settlements(p: EventsPayload | undefined, nameOf: (id: number) => string): Settlement[] {
  if (!p) return [];
  const ev = p.events;
  const byEpoch = new Map<number, Ev[]>();
  for (const e of ev) {
    const idx = e.args.epochIndex;
    if (idx === undefined) continue;
    const k = Number(idx);
    (byEpoch.get(k) ?? byEpoch.set(k, []).get(k)!).push(e);
  }
  const out: Settlement[] = [];
  let prev: Record<number, number> = {};
  for (const s of ev.filter((e) => e.name === "EpochSettled")) {
    const epoch = Number(s.args.epochIndex);
    const ids = (s.args.sleeveIds as (string | number)[]).map(Number);
    const ws = (s.args.weights as string[]).map((w) => Number(w) / 1e18);
    const rs = (s.args.returnsWad as string[]).map((r) => Number(r) / 1e18);
    const weights: Record<number, number> = {};
    const returns: Record<number, number> = {};
    ids.forEach((id, i) => ((weights[id] = ws[i]), (returns[id] = rs[i])));
    const deltas: Record<number, number> = {};
    for (const id of new Set([...ids, ...Object.keys(prev).map(Number)])) deltas[id] = (weights[id] ?? 0) - (prev[id] ?? 0);
    prev = weights;

    const same = byEpoch.get(epoch) ?? [];
    // the latest EpochDue at or before the settle: a gate-blocked attempt is retried by a later re-emit
    const due = same.filter((e) => e.name === "EpochDue" && e.block <= s.block).pop();
    const callbacks = [s.tx, ...same.filter((e) => e.name === "ReallocationStep" && e.tx !== s.tx).map((e) => e.tx)].filter((h, i, a) => a.indexOf(h) === i);
    const notes: string[] = [];
    for (const e of same) {
      const id = Number(e.args.sleeveId);
      if (e.name === "SleevePromoted") notes.push(`${nameOf(id)} promoted to live`);
      if (e.name === "SleeveRetired") notes.push(`${nameOf(id)} retired: ${RETIRE_REASON[Number(e.args.reason)] ?? "reason " + e.args.reason}`);
      if (e.name === "PoolFeeUpdated") notes.push(`Swap fee set to ${(Number(e.args.fee) / 10_000).toFixed(2)}% by curator vote`);
      if (e.name === "ProbationScored") notes.push(`${nameOf(id)}: probation epoch ${e.args.epochs} scored`);
      if (e.name === "PerfFeeAccrued") notes.push(`${nameOf(id)} earned a ${feeUsd(e.args.feeValue)} performance fee (escrowed)`);
      if (e.name === "PerfFeeClawedBack") notes.push(`${nameOf(id)}: escrowed fee clawed back`);
    }
    const infos = callbacks.map((h) => p.txs[h]);
    const known = infos.every(Boolean);
    out.push({
      epoch,
      block: s.block,
      time: s.time,
      tx: s.tx,
      nav: BigInt(s.args.nav as string),
      weights,
      returns,
      deltas,
      dueBlock: due ? due.block : null,
      dueTx: due ? due.tx : null,
      callbacks,
      notes,
      info: p.txs[s.tx],
      allClaimsOnly: known ? infos.every((t) => t!.erc20Transfers === 0) : null,
      allReactive: known ? infos.every((t) => t!.reactive) : null,
    });
  }
  return out;
}

/** Per-sleeve series across settlements. */
export function history(list: Settlement[], id: number) {
  return list.map((s) => ({ epoch: s.epoch, weight: s.weights[id] ?? 0, ret: s.returns[id] ?? null, time: s.time }));
}

export function probationHistory(p: EventsPayload | undefined, id: number) {
  if (!p) return [];
  return p.events
    .filter((e) => e.name === "ProbationScored" && Number(e.args.sleeveId) === id)
    .map((e) => ({
      epoch: Number(e.args.epochIndex),
      r: Number(e.args.rWad) / 1e18,
      cumVirtual: Number(e.args.cumVirtualWad) / 1e18,
      cumPassive: Number(e.args.cumPassiveWad) / 1e18,
      epochs: Number(e.args.epochs),
    }));
}
