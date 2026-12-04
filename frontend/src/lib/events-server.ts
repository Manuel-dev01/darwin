// Server-only: the hook's event history. The public RPC caps eth_getLogs at 1,000 blocks (~17 minutes on Unichain),
// so history comes from the Etherscan v2 logs API when ETHERSCAN_API_KEY is set, else from a bounded RPC scan.
import { decodeEventLog, toEventSelector, type Hex, type Log } from "viem";
import { darwinHookAbi } from "@/abi/generated";
import { publicClient } from "./chain";
import { CHAIN_ID, D, FROM_BLOCK, POOL_ID } from "./deployment";
import type { EventsPayload, Ev, TxInfo } from "./events";

const TRANSFER = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef";
// PoolManager Swap: a tx carrying one for our pool is a swap, so a ReallocationStep in it is the hook's keeper
// nudge (re-emitted from afterSwap while reallocation is stalled), not a settlement callback
const SWAP = toEventSelector("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");
const TOKENS = new Set([D.weth.toLowerCase(), D.usdc.toLowerCase()]);
const AUTOMATION = new Set(["EpochSettled", "ReallocationStep"]);
const RPC_CHUNK = 1000n;
const RPC_CHUNKS = 50;
const ETHERSCAN_PAGES = 100; // 100k logs; past that the payload says it is truncated
const TX_INFO_MAX = 300; // automation txs checked per payload (newest first); the rest are cached across requests
const FETCH_TIMEOUT_MS = 8_000;

type RawLog = { address: string; topics: Hex[]; data: Hex; blockNumber: bigint; transactionHash: Hex; logIndex: number; timeStamp?: number };

const toJson = (v: unknown): unknown =>
  typeof v === "bigint" ? v.toString() : Array.isArray(v) ? v.map(toJson) : v && typeof v === "object" ? Object.fromEntries(Object.entries(v).map(([k, x]) => [k, toJson(x)])) : v;

async function etherscanLogs(key: string): Promise<{ logs: RawLog[]; truncated: boolean }> {
  const out: RawLog[] = [];
  let from = FROM_BLOCK;
  let truncated = true;
  for (let page = 0; page < ETHERSCAN_PAGES; page++) {
    const url = `https://api.etherscan.io/v2/api?chainid=${CHAIN_ID}&module=logs&action=getLogs&address=${D.hook}&fromBlock=${from}&toBlock=latest&page=1&offset=1000&apikey=${key}`;
    const r = await fetch(url, { cache: "no-store", signal: AbortSignal.timeout(FETCH_TIMEOUT_MS) });
    const j = (await r.json()) as { status: string; message: string; result: unknown };
    if (!Array.isArray(j.result)) {
      if (j.message === "No records found") {
        truncated = false;
        break;
      }
      throw new Error(`${j.message}${typeof j.result === "string" ? `: ${j.result}` : ""}`);
    }
    const rows = j.result as { address: string; topics: Hex[]; data: Hex; blockNumber: string; transactionHash: Hex; logIndex: string; timeStamp: string }[];
    for (const x of rows)
      out.push({ address: x.address, topics: x.topics, data: x.data, blockNumber: BigInt(x.blockNumber), transactionHash: x.transactionHash, logIndex: Number(x.logIndex === "0x" ? 0 : x.logIndex), timeStamp: Number(x.timeStamp) });
    if (rows.length < 1000) {
      truncated = false;
      break;
    }
    from = BigInt(rows[rows.length - 1].blockNumber); // overlap one block; deduplicated below
  }
  const seen = new Set<string>();
  const logs = out.filter((l) => {
    const k = `${l.transactionHash}:${l.logIndex}`;
    if (seen.has(k)) return false;
    seen.add(k);
    return true;
  });
  return { logs, truncated };
}

async function rpcLogs(head: bigint): Promise<RawLog[]> {
  const start = head - RPC_CHUNK * BigInt(RPC_CHUNKS) > FROM_BLOCK ? head - RPC_CHUNK * BigInt(RPC_CHUNKS) : FROM_BLOCK;
  const ranges: [bigint, bigint][] = [];
  for (let b = start; b <= head; b += RPC_CHUNK) ranges.push([b, b + RPC_CHUNK - 1n > head ? head : b + RPC_CHUNK - 1n]);
  const out: RawLog[] = [];
  for (let i = 0; i < ranges.length; i += 10) {
    const batch = await Promise.all(ranges.slice(i, i + 10).map(([fromBlock, toBlock]) => publicClient.getLogs({ address: D.hook, fromBlock, toBlock })));
    for (const logs of batch)
      for (const l of logs as Log[])
        out.push({ address: l.address, topics: l.topics as Hex[], data: l.data, blockNumber: l.blockNumber!, transactionHash: l.transactionHash!, logIndex: l.logIndex! });
  }
  return out;
}

const txCache = new Map<string, TxInfo>();
async function txInfo(hash: Hex): Promise<TxInfo> {
  const hit = txCache.get(hash);
  if (hit) return hit;
  const [tx, rc] = await Promise.all([publicClient.getTransaction({ hash }), publicClient.getTransactionReceipt({ hash })]);
  const transfers = rc.logs.filter((l) => l.topics[0] === TRANSFER && TOKENS.has(l.address.toLowerCase())).length;
  const swap = rc.logs.some((l) => l.address.toLowerCase() === D.poolManager.toLowerCase() && l.topics[0] === SWAP && l.topics[1]?.toLowerCase() === POOL_ID.toLowerCase());
  const info: TxInfo = { from: tx.from, to: tx.to ?? null, reactive: (tx.to ?? "").toLowerCase() === D.callbackProxy.toLowerCase(), erc20Transfers: transfers, gasUsed: rc.gasUsed.toString(), swap };
  txCache.set(hash, info);
  return info;
}

let cache: { at: number; payload: EventsPayload } | null = null;
let inflight: Promise<EventsPayload> | null = null;

/** One build at a time per instance: concurrent requests share it instead of each re-running the scan. */
export function loadEvents(): Promise<EventsPayload> {
  if (cache && Date.now() - cache.at < 120_000) return Promise.resolve(cache.payload);
  inflight ??= build().finally(() => (inflight = null));
  return inflight;
}

async function build(): Promise<EventsPayload> {
  // one block behind the reported head: a lagging node behind the load balancer rejects a range past its own head
  const reported = await publicClient.getBlockNumber({ cacheTime: 0 });
  const head = reported > 0n ? reported - 1n : reported;
  const key = process.env.ETHERSCAN_API_KEY;
  let source: EventsPayload["source"] = "rpc";
  let fallbackReason: string | undefined;
  let truncated = false;
  let raw: RawLog[];
  if (key) {
    try {
      const r = await etherscanLogs(key);
      raw = r.logs;
      truncated = r.truncated;
      source = "etherscan";
    } catch (e) {
      fallbackReason = `Etherscan unavailable (${e instanceof Error ? e.message : String(e)})`;
      console.error(`[events] ${fallbackReason}; falling back to the RPC window`);
      raw = await rpcLogs(head);
    }
  } else {
    fallbackReason = "no Etherscan key on the server";
    raw = await rpcLogs(head);
  }

  const events: Ev[] = [];
  for (const l of raw) {
    try {
      const d = decodeEventLog({ abi: darwinHookAbi, data: l.data, topics: l.topics as [Hex, ...Hex[]] });
      events.push({ name: d.eventName, args: toJson(d.args) as Record<string, unknown>, block: Number(l.blockNumber), time: l.timeStamp ?? null, tx: l.transactionHash, logIndex: l.logIndex });
    } catch {
      // not ours (e.g. an ERC-6909 event without a matching fragment); skip
    }
  }
  events.sort((a, b) => a.block - b.block || a.logIndex - b.logIndex);

  // automation facts for settlement transactions, newest first (cached per tx, so later requests only add new ones)
  const autoTx = [...new Set(events.filter((e) => AUTOMATION.has(e.name)).map((e) => e.tx))].slice(-TX_INFO_MAX);
  const txs: Record<string, TxInfo> = {};
  for (let i = 0; i < autoTx.length; i += 10) {
    const infos = await Promise.all(autoTx.slice(i, i + 10).map((h) => txInfo(h as Hex).catch(() => null)));
    infos.forEach((t, k) => t && (txs[autoTx[i + k]] = t));
  }
  if (source === "rpc") {
    const blocks = [...new Set(events.filter((e) => e.time === null && AUTOMATION.has(e.name)).map((e) => e.block))].slice(-80);
    const times = new Map<number, number>();
    for (let i = 0; i < blocks.length; i += 10) {
      const bs = await Promise.all(blocks.slice(i, i + 10).map((b) => publicClient.getBlock({ blockNumber: BigInt(b) }).catch(() => null)));
      bs.forEach((b) => b && times.set(Number(b.number), Number(b.timestamp)));
    }
    for (const e of events) if (e.time === null) e.time = times.get(e.block) ?? null;
  }

  const payload: EventsPayload = { updatedAt: Math.floor(Date.now() / 1000), head: Number(head), source, fallbackReason, truncated, events, txs };
  cache = { at: Date.now(), payload };
  return payload;
}
