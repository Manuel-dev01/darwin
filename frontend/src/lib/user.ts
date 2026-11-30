"use client";
import { useQuery } from "@tanstack/react-query";
import { hexToBigInt, type Address } from "viem";
import { darwinHookAbi, mockErc20Abi } from "@/abi/generated";
import { publicClient } from "./chain";
import { D, POOL_ID } from "./deployment";

export const SHARE_ID = hexToBigInt(POOL_ID);

const bal = (token: Address, a: Address) =>
  publicClient.readContract({ address: token, abi: mockErc20Abi, functionName: "balanceOf", args: [a] });
const allow = (token: Address, a: Address) =>
  publicClient.readContract({ address: token, abi: mockErc20Abi, functionName: "allowance", args: [a, D.hook] });

export async function fetchUser(a: Address) {
  const [shares, weth, usdc, wethAllow, usdcAllow, eth, exit] = await Promise.all([
    publicClient.readContract({ address: D.hook, abi: darwinHookAbi, functionName: "balanceOf", args: [a, SHARE_ID] }),
    bal(D.weth, a),
    bal(D.usdc, a),
    allow(D.weth, a),
    allow(D.usdc, a),
    publicClient.getBalance({ address: a }),
    publicClient.readContract({ address: D.hook, abi: darwinHookAbi, functionName: "exitClaim", args: [POOL_ID, a] }),
  ]);
  return { shares, weth, usdc, wethAllow, usdcAllow, eth, exitShares: exit[0], exitUnlockAt: Number(exit[1]) };
}

export function useUser(a: Address | undefined) {
  return useQuery({ queryKey: ["user", a], queryFn: () => fetchUser(a!), enabled: !!a, refetchInterval: 15_000 });
}
