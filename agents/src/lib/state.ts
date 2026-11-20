/** Small JSON state file for the curator (gitignored under agents/.state/). */
import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { Ranges, TickSample } from "./policy.js";

export interface CuratorState {
  version: 1;
  /** keyed by lowercase verifyingContract + poolId so one file can serve several deployments */
  pools: Record<string, PoolState>;
}

export interface PoolState {
  lastNonce: string; // uint64 as decimal string
  history: TickSample[];
  lastSubmitted: (Ranges & { validUntil: string; txHash: string; nonce: string }) | null;
}

export const DEFAULT_STATE_FILE = resolve(dirname(fileURLToPath(import.meta.url)), "../../.state/curator.json");

export function stateKey(strategy: string, poolId: string): string {
  return `${strategy.toLowerCase()}:${poolId.toLowerCase()}`;
}

export function emptyPoolState(): PoolState {
  return { lastNonce: "0", history: [], lastSubmitted: null };
}

export function readState(file: string): CuratorState {
  try {
    const parsed = JSON.parse(readFileSync(file, "utf8")) as Partial<CuratorState>;
    if (parsed.version === 1 && parsed.pools && typeof parsed.pools === "object") return parsed as CuratorState;
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code !== "ENOENT") throw err;
  }
  return { version: 1, pools: {} };
}

/** Atomic write (temp file + rename). */
export function writeState(file: string, state: CuratorState): void {
  mkdirSync(dirname(file), { recursive: true });
  const tmp = `${file}.tmp`;
  writeFileSync(tmp, `${JSON.stringify(state, null, 2)}\n`);
  renameSync(tmp, file);
}

/** Append a sample, dropping samples older than maxAgeSec and keeping at most maxLen. */
export function pushSample(history: TickSample[], sample: TickSample, maxLen: number, maxAgeSec: number): TickSample[] {
  const out = history.filter((s) => s.t < sample.t && sample.t - s.t <= maxAgeSec);
  out.push(sample);
  return out.slice(-maxLen);
}

/** Next nonce: the contract is the source of truth; local state only reports drift. */
export function nextNonce(onchainLast: bigint): bigint {
  return onchainLast + 1n;
}
