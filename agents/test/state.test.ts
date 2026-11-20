import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { emptyPoolState, nextNonce, pushSample, readState, stateKey, writeState } from "../src/lib/state.js";

const dirs: string[] = [];
afterEach(() => {
  for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
});

describe("curator state", () => {
  it("reads an empty state when the file is missing, and round-trips", () => {
    const dir = mkdtempSync(join(tmpdir(), "darwin-agents-"));
    dirs.push(dir);
    const file = join(dir, "nested", "curator.json");
    const s = readState(file);
    expect(s).toEqual({ version: 1, pools: {} });
    const key = stateKey("0xABC", "0xDEF");
    expect(key).toBe("0xabc:0xdef");
    s.pools[key] = { ...emptyPoolState(), lastNonce: "7", history: [{ t: 1, tick: -5 }] };
    writeState(file, s);
    expect(readState(file)).toEqual(s);
  });

  it("pushSample keeps time order, drops stale and caps length", () => {
    let h = [] as { t: number; tick: number }[];
    for (let i = 0; i < 10; i++) h = pushSample(h, { t: i * 100, tick: i }, 5, 10_000);
    expect(h.map((s) => s.tick)).toEqual([5, 6, 7, 8, 9]);
    h = pushSample(h, { t: 5000, tick: 99 }, 5, 1000);
    expect(h).toEqual([{ t: 5000, tick: 99 }]);
    // a sample not newer than the last one replaces the newer tail (clock went backwards)
    h = pushSample([{ t: 10, tick: 1 }, { t: 20, tick: 2 }], { t: 15, tick: 3 }, 5, 1000);
    expect(h).toEqual([{ t: 10, tick: 1 }, { t: 15, tick: 3 }]);
  });

  it("next nonce follows the contract", () => {
    expect(nextNonce(0n)).toBe(1n);
    expect(nextNonce(41n)).toBe(42n);
  });
});
