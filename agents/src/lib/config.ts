/**
 * Environment loading shared by both bots. Reads process.env, optionally preloaded from the file named by ENV_FILE.
 * The private key is validated and returned as an account; it is never logged.
 */
import { existsSync } from "node:fs";
import { generatePrivateKey, privateKeyToAccount, type PrivateKeyAccount } from "viem/accounts";
import { getAddress, isAddress, isHex, type Address, type Hex } from "viem";
import { computePoolId, type PoolKey } from "./price.js";

/** Chains the bots are allowed to talk to: Unichain Sepolia, Ethereum Sepolia. */
export const TESTNET_CHAIN_IDS: ReadonlySet<number> = new Set([1301, 11155111]);

export const DEFAULTS = {
  RPC_URL: "https://sepolia.unichain.org",
  STATE_VIEW: "0xc199f1072a74d4e905aba1a84d9a45e2546b6222",
  POOL_SWAP_TEST: "0x9140a78c1a137c7ff1c151ec8231272af78a99a4",
  FEE: 0x800000, // dynamic fee flag
  TICK_SPACING: 60,
} as const;

export function loadEnvFile(): void {
  const file = process.env.ENV_FILE;
  if (!file) return;
  if (!existsSync(file)) throw new Error(`ENV_FILE not found: ${file}`);
  process.loadEnvFile(file);
}

export function str(name: string, fallback?: string): string {
  const v = process.env[name];
  if (v !== undefined && v !== "") return v;
  if (fallback !== undefined) return fallback;
  throw new Error(`missing env ${name}`);
}

export function address(name: string, fallback?: string): Address {
  const v = str(name, fallback);
  if (!isAddress(v, { strict: false })) throw new Error(`env ${name} is not an address`);
  return getAddress(v);
}

export function int(name: string, fallback?: number): number {
  const raw = str(name, fallback === undefined ? undefined : String(fallback));
  const v = Number(raw);
  if (!Number.isSafeInteger(v)) throw new Error(`env ${name} must be an integer`);
  return v;
}

export function num(name: string, fallback?: number): number {
  const raw = str(name, fallback === undefined ? undefined : String(fallback));
  const v = Number(raw);
  if (!Number.isFinite(v)) throw new Error(`env ${name} must be a number`);
  return v;
}

export function big(name: string, fallback?: bigint): bigint {
  const raw = str(name, fallback === undefined ? undefined : fallback.toString());
  try {
    return BigInt(raw);
  } catch {
    throw new Error(`env ${name} must be an integer`);
  }
}

export function flag(name: string): boolean {
  const v = process.env[name];
  return v === "1" || v === "true";
}

export function poolKeyFromEnv(): PoolKey {
  return {
    currency0: address("TOKEN0"),
    currency1: address("TOKEN1"),
    fee: int("FEE", DEFAULTS.FEE),
    tickSpacing: int("TICK_SPACING", DEFAULTS.TICK_SPACING),
    hooks: address("HOOK"),
  };
}

/** POOL_ID if given (must match the key when both are known), else computed from the key. */
export function poolIdFromEnv(key: PoolKey): Hex {
  const computed = computePoolId(key);
  const given = process.env.POOL_ID;
  if (given) {
    if (!isHex(given) || given.length !== 66) throw new Error("env POOL_ID must be a bytes32 hex string");
    if (given.toLowerCase() !== computed.toLowerCase()) throw new Error("env POOL_ID does not match the pool key");
  }
  return computed;
}

export interface Signer {
  account: PrivateKeyAccount;
  ephemeral: boolean;
}

/**
 * PRIVATE_KEY (testnet-only) as an account. In DRY_RUN without a key, an in-memory throwaway key is used purely
 * for address derivation; it is never persisted or printed.
 */
export function signerFromEnv(dryRun: boolean): Signer {
  const pk = process.env.PRIVATE_KEY;
  if (pk) {
    const hex = (pk.startsWith("0x") ? pk : `0x${pk}`) as Hex;
    if (!isHex(hex) || hex.length !== 66) throw new Error("env PRIVATE_KEY is malformed (expected 32-byte hex)");
    return { account: privateKeyToAccount(hex), ephemeral: false };
  }
  if (dryRun) return { account: privateKeyToAccount(generatePrivateKey()), ephemeral: true };
  throw new Error("missing env PRIVATE_KEY (or set DRY_RUN=1)");
}

export function assertTestnet(chainId: number): void {
  if (!TESTNET_CHAIN_IDS.has(chainId)) {
    throw new Error(`refusing to run on chain ${chainId}: testnets only (${[...TESTNET_CHAIN_IDS].join(", ")})`);
  }
}
