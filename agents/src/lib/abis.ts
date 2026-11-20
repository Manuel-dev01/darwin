import { parseAbi } from "viem";

export const oracleAdapterAbi = parseAbi([
  "function sqrtPriceX96() view returns (uint160)",
  "function isFresh() view returns (bool)",
]);

export const stateViewAbi = parseAbi([
  "function getSlot0(bytes32 poolId) view returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee)",
]);

export const poolSwapTestAbi = parseAbi([
  "struct PoolKey { address currency0; address currency1; uint24 fee; int24 tickSpacing; address hooks; }",
  "struct SwapParams { bool zeroForOne; int256 amountSpecified; uint160 sqrtPriceLimitX96; }",
  "struct TestSettings { bool takeClaims; bool settleUsingBurn; }",
  "function swap(PoolKey key, SwapParams params, TestSettings testSettings, bytes hookData) payable returns (int256 delta)",
]);

export const erc20Abi = parseAbi([
  "function allowance(address owner, address spender) view returns (uint256)",
  "function approve(address spender, uint256 amount) returns (bool)",
  "function balanceOf(address account) view returns (uint256)",
  "function decimals() view returns (uint8)",
  "function symbol() view returns (string)",
]);

export const signedRangeStrategyAbi = parseAbi([
  "struct RangeUpdate { bytes32 poolId; int24 baseLower; int24 baseUpper; int24 limitLower; int24 limitUpper; uint64 nonce; uint64 validUntil; }",
  "function submit(RangeUpdate u, bytes signature)",
  "function lastNonce(bytes32 poolId) view returns (uint64)",
]);
