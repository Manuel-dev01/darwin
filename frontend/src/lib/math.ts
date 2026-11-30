// Prices are dUSDC per dWETH (token1 per token0), adjusted for decimals (18 and 6).
const Q96 = 2 ** 96;
const DEC = 1e12; // 10^(18 - 6)

export const WAD = 10n ** 18n;

export function priceFromSqrt(sqrtPriceX96: bigint): number {
  const r = Number(sqrtPriceX96) / Q96;
  return r * r * DEC;
}

export function priceFromTick(tick: number): number {
  return Math.pow(1.0001, tick) * DEC;
}

export const MIN_TICK = -887220; // usable for spacing 60
export const MAX_TICK = 887220;

/** Value in raw dUSDC of raw amounts at a dUSDC-per-dWETH price. */
export function valueRaw(amount0: bigint, amount1: bigint, price: number): number {
  return (Number(amount0) / 1e18) * price * 1e6 + Number(amount1);
}

export const wadToNumber = (x: bigint) => Number(x) / 1e18;

/** |a - b| / b in bps. */
export const deviationBps = (a: number, b: number) => (b === 0 ? 0 : (Math.abs(a - b) / b) * 10_000);

/** ShareMath.valueForShares: shares * (nav + 1) / (supply + 1e6), raw dUSDC. */
export function valueForShares(shares: bigint, supply: bigint, nav: bigint): bigint {
  return (shares * (nav + 1n)) / (supply + 1_000_000n);
}

/** ShareMath.sharesForValue: value * (supply + 1e6) / (nav + 1). */
export function sharesForValue(value: bigint, supply: bigint, nav: bigint): bigint {
  return (value * (supply + 1_000_000n)) / (nav + 1n);
}

/** ProbationLogic.passes: the 20% haircut virtual reward beats the passive expert. */
export function probationPasses(cumVirtual: bigint, cumPassive: bigint): boolean {
  const abs = cumVirtual < 0n ? -cumVirtual : cumVirtual;
  return cumVirtual - abs / 5n > cumPassive;
}
