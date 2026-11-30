// Live deployment on Unichain Sepolia (1301). Source of truth: repo/deployments/1301.json.
import type { Address, Hex } from "viem";

export const CHAIN_ID = 1301;
export const RPC_URL = process.env.NEXT_PUBLIC_RPC_URL || "https://sepolia.unichain.org";
export const EXPLORER = "https://sepolia.uniscan.xyz";
export const LASNA_EXPLORER = "https://lasna.reactscan.net";

export const D = {
  hook: "0x9797C655b26F5Fe344F7119342bcABb6B89c38C0",
  extension: "0x6075029297dfCB7835d1a75f6a675D25014994da",
  lens: "0x22cC2625370f849E30BF8812732Dc417FE087513",
  oracle: "0x86453aC89b5ad066de37152Aa25A020693CE48eb",
  weth: "0x33B55Bb3d77107391c13A79d1E3BC3042fD9040d",
  usdc: "0xe438F4aB38CE2EB9cf17E449e7D6812D63736397",
  receiver: "0x96F4cdfd1268cB86B9151c6Ec5c2cFA3958c07B4",
  rsc: "0x77D268ce650027b0c00afE0cc6923d342fC1ddDF",
  stateView: "0xc199f1072a74d4e905aba1a84d9a45e2546b6222",
  poolManager: "0x00b036b58a818b1bc34d502d3fe730db729e62ac",
  /** Reactive's callback proxy on Unichain Sepolia: the `to` of every automated settlement. */
  callbackProxy: "0x775c9B990ADe401060B78D0e98684eEf8d2466C1",
} as const satisfies Record<string, string>;

export const POOL_ID: Hex = "0x342d5ee576c0293c9df70e9f8d0d1038cca26be5d50d574902fb9039bdf479e6";
/** First block worth scanning for the current hook's events (deployment, 2026-11-26). */
export const FROM_BLOCK = 68_870_000n;

export const POOL_KEY = {
  currency0: D.weth as Address,
  currency1: D.usdc as Address,
  fee: 0x800000, // dynamic-fee flag
  tickSpacing: 60,
  hooks: D.hook as Address,
} as const;

export const TOKENS = {
  weth: { address: D.weth as Address, symbol: "dWETH", decimals: 18 },
  usdc: { address: D.usdc as Address, symbol: "dUSDC", decimals: 6 },
} as const;

/** Shares start at 1e6 per raw dUSDC unit (ShareMath.VIRTUAL_SHARES), so 12 decimals make 1 share ~ 1 dUSDC. */
export const SHARE_DECIMALS = 12;

export type StrategyInfo = { name: string; short: string; desc: string };
export const STRATEGIES: Record<string, StrategyInfo> = {
  "0x124ecde646adb61390f2f997335f3d23da4c1247": { name: "Passive Benchmark", short: "Passive", desc: "Full range, always present" },
  "0x7d8ec050f6e0e8f071ef765606ac76508b7c3dcd": { name: "VolBand", short: "VolBand", desc: "Range width follows realised volatility" },
  "0xbc03bd9e8d607bcc7a1259d33b84e32d20d32b10": { name: "Momentum Skew", short: "Momentum", desc: "Leans its range into the trend" },
  "0x0ad6302f574041390ea6af5d4513d59a283afe72": { name: "Mean Revert", short: "Mean Revert", desc: "Bets the pool price returns to the oracle" },
  "0xfeec9f8c88addc09262996ae64aeb3e4307d2708": { name: "Signed Range Agent", short: "Agent", desc: "Off-chain agent signs ranges (EIP-712)" },
};

export function strategyInfo(addr: string, id: number): StrategyInfo {
  return STRATEGIES[addr.toLowerCase()] ?? { name: `Curator #${id}`, short: `#${id}`, desc: "Custom strategy contract" };
}

export const txUrl = (h: string) => `${EXPLORER}/tx/${h}`;
export const addrUrl = (a: string) => `${EXPLORER}/address/${a}`;
export const lasnaAddrUrl = (a: string) => `${LASNA_EXPLORER}/address/${a}`;
