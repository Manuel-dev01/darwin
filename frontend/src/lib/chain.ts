import { createPublicClient, defineChain, http } from "viem";
import { CHAIN_ID, EXPLORER, RPC_URL } from "./deployment";

export const unichainSepolia = defineChain({
  id: CHAIN_ID,
  name: "Unichain Sepolia",
  nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
  rpcUrls: { default: { http: [RPC_URL] } },
  blockExplorers: { default: { name: "Uniscan", url: EXPLORER } },
  contracts: { multicall3: { address: "0xcA11bde05977b3631167028862bE2a173976CA11" } },
  testnet: true,
});

export const publicClient = createPublicClient({
  chain: unichainSepolia,
  transport: http(RPC_URL, { batch: { wait: 16 } }),
});
