// Server-only: the hook's event history. The public RPC caps eth_getLogs at 1,000 blocks (~17 minutes on Unichain),
// so history comes from the Etherscan v2 logs API when ETHERSCAN_API_KEY is set, else from a bounded RPC scan.
import { decodeEventLog, type Hex, type Log } from "viem";
import { darwinHookAbi } from "@/abi/generated";
import { publicClient } from "./chain";
import { CHAIN_ID, D, FROM_BLOCK } from "./deployment";
import type { EventsPayload, Ev, TxInfo } from "./events";

const TRANSFER = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef";
const TOKENS = new Set([D.weth.toLowerCase(), D.usdc.toLowerCase()]);
const AUTOMATION = new Set(["EpochSettled", "ReallocationStep"]);
const RPC_CHUNK = 1000n;
const RPC_CHUNKS = 50;

type RawLog = { address: string; topics: Hex[]; data: Hex; blockNumber: bigint; transactionHash: Hex; logIndex: number; timeStamp?: number };

const toJson = (v: unknown): unknown =>
  typeof v === "bigint" ? v.toString() : Array.isArray(v) ? v.map(toJson) : v && typeof v === "object" ? Object.fromEntries(Object.entries(v).map(([k, x]) => [k, toJson(x)])) : v;

async function etherscanLogs(key: string): Promise<RawLog[]> {
  const out: RawLog[] = [];
  let from = FROM_BLOCK;
  for (let guard = 0; guard < 20; guard++) {
    const url = `https://api.etherscan.io/v2/api?chainid=${CHAIN_ID}&module=logs&action=getLogs&address=${D.hook}&fromBlock=${from}&toBlock=latest&page=1&offset=1000&apikey=${key}`;
    const r = await fetch(url, { cache: "no-store" });
    const j = (await r.json()) as { status: string; message: string; result: unknown };
    if (!Array.isArray(j.result)) {
      if (j.message === "No records found") break;
      throw new Error(`etherscan: ${j.message}`);
    }
    const rows = j.result as { address: string; topics: Hex[]; data: Hex; blockNumber: string; transactionHash: Hex; logIndex: string; timeStamp: string }[];
    for (const x of rows)
      out.push({ address: x.address, topics: x.topics, data: x.data, blockNumber: BigInt(x.blockNumber), transactionHash: x.transactionHash, logIndex: Number(x.logIndex === "0x" ? 0 : x.logIndex), timeStamp: Number(x.timeStamp) });
    if (rows.length < 1000) break;
    from = BigInt(rows[rows.length - 1].blockNumber); // overlap one block; deduplicated below
  }
  const seen = new Set<string>();
  return out.filter((l) => {
    const k = `${l.transactionHash}:${l.logIndex}`;
    if (seen.has(k)) return false;
    seen.add(k);
    return true;
  });
}

async function rpcLogs(head: bigint): Promise<RawLog[]> {
  const start = head - RPC_CHUNK * BigInt(RPC_CHUNKS) > FROM_BLOCK ? head - RPC_CHUNK * BigInt(RPC_CHUNKS) : FROM_BLOCK;
  const ranges: [bigint, bigint][] = [];
  for (let b = start; b <= head; b += RPC_CHUNK) ranges.push([b, b + RPC_CHUNK - 1n > head ? head : b + RPC_CHUNK - 1n]);
  const out: RawLog[] = [];
  for (let i = 0; i < ranges.length; i += 6) {
    const batch = await Promise.all(ranges.slice(i, i + 6).map(([fromBlock, toBlock]) => publicClient.getLogs({ address: D.hook, fromBlock, toBlock })));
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
  const info: TxInfo = { from: tx.from, to: tx.to ?? null, reactive: (tx.to ?? "").toLowerCase() === D.callbackProxy.toLowerCase(), erc20Transfers: transfers, gasUsed: rc.gasUsed.toString() };
  txCache.set(hash, info);
  return info;
}

let cache: { at: number; payload: EventsPayload } | null = null;

export async function loadEvents(): Promise<EventsPayload> {
  if (cache && Date.now() - cache.at < 20_000) return cache.payload;
  const head = await publicClient.getBlockNumber();
  const key = process.env.ETHERSCAN_API_KEY;
  let source: EventsPayload["source"] = "rpc";
  let raw: RawLog[];
  if (key) {
    try {
      raw = await etherscanLogs(key);
      source = "etherscan";
    } catch {
      raw = await rpcLogs(head);
    }
  } else raw = await rpcLogs(head);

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

  // timestamps for the RPC path, and automation facts for settlement transactions (newest 80)
  const autoTx = [...new Set(events.filter((e) => AUTOMATION.has(e.name)).map((e) => e.tx))].slice(-80);
  const txs: Record<string, TxInfo> = {};
  for (let i = 0; i < autoTx.length; i += 8) {
    const infos = await Promise.all(autoTx.slice(i, i + 8).map((h) => txInfo(h as Hex).catch(() => null)));
    infos.forEach((t, k) => t && (txs[autoTx[i + k]] = t));
  }
  if (source === "rpc") {
    const blocks = [...new Set(events.filter((e) => e.time === null && AUTOMATION.has(e.name)).map((e) => e.block))].slice(-80);
    const times = new Map<number, number>();
    for (let i = 0; i < blocks.length; i += 8) {
      const bs = await Promise.all(blocks.slice(i, i + 8).map((b) => publicClient.getBlock({ blockNumber: BigInt(b) }).catch(() => null)));
      bs.forEach((b) => b && times.set(Number(b.number), Number(b.timestamp)));
    }
    for (const e of events) if (e.time === null) e.time = times.get(e.block) ?? null;
  }

  const payload: EventsPayload = { updatedAt: Math.floor(Date.now() / 1000), head: Number(head), source, events, txs };
  cache = { at: Date.now(), payload };
  return payload;
}
