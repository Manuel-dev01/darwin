"use client";
import { useQuery } from "@tanstack/react-query";

export type TxInfo = { from: string; to: string | null; reactive: boolean; erc20Transfers: number; gasUsed: string; swap?: boolean };
export type Ev = { name: string; args: Record<string, unknown>; block: number; time: number | null; tx: string; logIndex: number };
export type EventsPayload = {
  updatedAt: number;
  head: number;
  source: "etherscan" | "rpc";
  fallbackReason?: string; // why full history is not available (source "rpc")
  truncated?: boolean; // Etherscan page cap reached: the newest events may be missing
  events: Ev[];
  txs: Record<string, TxInfo>;
};

/** History covers everything since deployment (not just the RPC window). */
export const fullHistory = (p: EventsPayload | undefined) => !!p && p.source === "etherscan" && !p.truncated;

export function useEvents() {
  return useQuery({
    queryKey: ["events"],
    queryFn: async (): Promise<EventsPayload> => {
      const r = await fetch("/api/events", { signal: AbortSignal.timeout(65_000) });
      // a platform timeout returns an HTML page, not JSON
      const j = (await r.json().catch(() => null)) as (EventsPayload & { error?: string }) | null;
      if (!r.ok || !j) throw new Error(j?.error ?? `history service returned HTTP ${r.status}`);
      return j;
    },
    // history changes once per 30-minute epoch; the route is CDN-cached for 2 minutes, so polling faster only costs CPU
    refetchInterval: 120_000,
    staleTime: 60_000,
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
  deltas: Record<number, number> | null; // weight change vs the previous settlement (null: previous not loaded)
  dueBlock: number | null;
  dueTx: string | null;
  callbacks: string[]; // settle + reallocation txs, in order
  nudges: string[]; // swaps that re-emitted the reallocation cursor while it was stalled (not callbacks)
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
  // a retired, drained slot is reused by the next registration: notes before that belong to the earlier curator
  const regs = new Map<number, number[]>();
  for (const e of ev) {
    if (e.name !== "SleeveRegistered") continue;
    const id = Number(e.args.sleeveId);
    regs.set(id, [...(regs.get(id) ?? []), e.block]);
  }
  const who = (id: number, block: number) => ((regs.get(id) ?? []).some((b) => b > block) ? `sleeve #${id} (earlier curator)` : nameOf(id));
  const out: Settlement[] = [];
  let prev: Record<number, number> | null = null;
  for (const s of ev.filter((e) => e.name === "EpochSettled")) {
    const epoch = Number(s.args.epochIndex);
    const ids = (s.args.sleeveIds as (string | number)[]).map(Number);
    const ws = (s.args.weights as string[]).map((w) => Number(w) / 1e18);
    const rs = (s.args.returnsWad as string[]).map((r) => Number(r) / 1e18);
    const weights: Record<number, number> = {};
    const returns: Record<number, number> = {};
    ids.forEach((id, i) => ((weights[id] = ws[i]), (returns[id] = rs[i])));
    // the genesis settlement starts from nothing; any other first-loaded settlement has an unknown predecessor
    const base = prev ?? (epoch === 0 ? {} : null);
    let deltas: Record<number, number> | null = null;
    if (base) {
      const d: Record<number, number> = {};
      for (const id of new Set([...ids, ...Object.keys(base).map(Number)])) d[id] = (weights[id] ?? 0) - (base[id] ?? 0);
      deltas = d;
    }
    prev = weights;

    const same = byEpoch.get(epoch) ?? [];
    // the latest EpochDue at or before the settle: a gate-blocked attempt is retried by a later re-emit
    const due = same.filter((e) => e.name === "EpochDue" && e.block <= s.block).pop();
    const steps = [...new Set(same.filter((e) => e.name === "ReallocationStep" && e.tx !== s.tx).map((e) => e.tx))];
    const nudges = steps.filter((h) => p.txs[h]?.swap);
    const callbacks = [s.tx, ...steps.filter((h) => !p.txs[h]?.swap)];
    const notes: string[] = [];
    for (const e of same) {
      const id = Number(e.args.sleeveId);
      const nm = who(id, e.block);
      if (e.name === "SleevePromoted") notes.push(`${nm} promoted to live`);
      if (e.name === "SleeveRetired") notes.push(`${nm} retired: ${RETIRE_REASON[Number(e.args.reason)] ?? "reason " + e.args.reason}`);
      if (e.name === "PoolFeeUpdated") notes.push(`Swap fee set to ${(Number(e.args.fee) / 10_000).toFixed(2)}% by curator vote`);
      if (e.name === "ProbationScored") notes.push(`${nm}: probation epoch ${e.args.epochs} scored`);
      if (e.name === "PerfFeeAccrued") notes.push(`${nm} earned a ${feeUsd(e.args.feeValue)} performance fee (escrowed)`);
      if (e.name === "PerfFeeClawedBack") notes.push(`${nm}: escrowed fee clawed back`);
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
      nudges,
      notes,
      info: p.txs[s.tx],
      allClaimsOnly: known ? infos.every((t) => t!.erc20Transfers === 0) : null,
      allReactive: known ? infos.every((t) => t!.reactive) : null,
    });
  }
  return out;
}

/** Block of the current occupant's registration in slot `id` (slots are reused after a retired sleeve drains). */
export function occupancyStart(p: EventsPayload | undefined, id: number): number {
  if (!p) return 0;
  const regs = p.events.filter((e) => e.name === "SleeveRegistered" && Number(e.args.sleeveId) === id);
  return regs.length ? regs[regs.length - 1].block : 0;
}

/** Events about the current occupant of slot `id` only. */
export function sleeveEvents(p: EventsPayload | undefined, id: number) {
  if (!p) return [];
  const since = occupancyStart(p, id);
  return p.events.filter((e) => e.block >= since && e.args.sleeveId !== undefined && Number(e.args.sleeveId) === id);
}

/** Per-sleeve series across settlements, from the current occupant's registration on. */
export function history(list: Settlement[], id: number, since = 0) {
  return list.filter((s) => s.block >= since).map((s) => ({ epoch: s.epoch, weight: s.weights[id] ?? 0, ret: s.returns[id] ?? null, time: s.time }));
}

export function probationHistory(p: EventsPayload | undefined, id: number) {
  if (!p) return [];
  return sleeveEvents(p, id)
    .filter((e) => e.name === "ProbationScored")
    .map((e) => ({
      epoch: Number(e.args.epochIndex),
      r: Number(e.args.rWad) / 1e18,
      cumVirtual: Number(e.args.cumVirtualWad) / 1e18,
      cumPassive: Number(e.args.cumPassiveWad) / 1e18,
      epochs: Number(e.args.epochs),
    }));
}
