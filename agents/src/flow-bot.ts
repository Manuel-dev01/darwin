/**
 * Darwin flow-bot: the testnet market.
 *
 * Every INTERVAL_SEC it reads the oracle price (Darwin oracle adapter) and the pool price (v4 StateView), then
 *   1. arbitrages the pool back to the oracle when they differ by more than ARB_THRESHOLD_BPS, and
 *   2. with probability NOISE_PROB sends a random-direction lognormal-sized trade, price-limited so the pool never
 *      moves more than MAX_NOISE_BPS from the oracle.
 * Swaps go through the v4 PoolSwapTest router. DRY_RUN=1 logs intended actions and never sends transactions.
 */
import {
  createPublicClient,
  createWalletClient,
  http,
  maxUint256,
  zeroAddress,
  type Address,
  type Hex,
  type PublicClient,
  type WalletClient,
} from "viem";
import { unichainSepolia } from "viem/chains";
import { erc20Abi, oracleAdapterAbi, poolSwapTestAbi, stateViewAbi } from "./lib/abis.js";
import {
  DEFAULTS,
  address,
  assertTestnet,
  big,
  flag,
  int,
  loadEnvFile,
  num,
  poolIdFromEnv,
  poolKeyFromEnv,
  signerFromEnv,
  str,
} from "./lib/config.js";
import { errorMessage, logLine } from "./lib/log.js";
import {
  deviationBps,
  planArb,
  planNoise,
  signedDeviationBps,
  sqrtPriceX96ToNumber,
  token0ToToken1,
  type PoolKey,
  type Rng,
} from "./lib/price.js";

interface FlowConfig {
  rpcUrl: string;
  oracleAdapter: Address;
  stateView: Address;
  poolSwapTest: Address;
  key: PoolKey;
  poolId: Hex;
  intervalSec: number;
  arbThresholdBps: bigint;
  arbMaxIn: bigint;
  noiseProb: number;
  noiseMedian: bigint;
  noiseSigma: number;
  noiseMax: bigint;
  maxNoiseBps: bigint;
  dryRun: boolean;
  once: boolean;
}

function loadConfig(): FlowConfig {
  loadEnvFile();
  const key = poolKeyFromEnv();
  const noiseMedian = big("NOISE_MEDIAN", 10n ** 15n);
  return {
    rpcUrl: str("UNICHAIN_SEPOLIA_RPC_URL", DEFAULTS.RPC_URL),
    oracleAdapter: address("ORACLE_ADAPTER"),
    stateView: address("STATE_VIEW", DEFAULTS.STATE_VIEW),
    poolSwapTest: address("POOL_SWAP_TEST", DEFAULTS.POOL_SWAP_TEST),
    key,
    poolId: poolIdFromEnv(key),
    intervalSec: int("INTERVAL_SEC", 30),
    arbThresholdBps: big("ARB_THRESHOLD_BPS", 10n),
    arbMaxIn: big("ARB_MAX_IN", 10n ** 30n),
    noiseProb: num("NOISE_PROB", 0.5),
    noiseMedian,
    noiseSigma: num("NOISE_SIGMA", 1.0),
    noiseMax: big("NOISE_MAX", noiseMedian * 20n),
    maxNoiseBps: big("MAX_NOISE_BPS", 30n),
    dryRun: flag("DRY_RUN"),
    once: flag("ONCE"),
  };
}

interface Ctx {
  cfg: FlowConfig;
  pub: PublicClient;
  wallet: WalletClient;
  account: ReturnType<typeof signerFromEnv>["account"];
  ephemeral: boolean;
  rng: Rng;
  tick: number;
}

async function readPrices(ctx: Ctx): Promise<{ oracleSqrt: bigint; poolSqrt: bigint; poolTick: number }> {
  const [oracleSqrt, slot0] = await Promise.all([
    ctx.pub.readContract({ address: ctx.cfg.oracleAdapter, abi: oracleAdapterAbi, functionName: "sqrtPriceX96" }),
    ctx.pub.readContract({
      address: ctx.cfg.stateView,
      abi: stateViewAbi,
      functionName: "getSlot0",
      args: [ctx.cfg.poolId],
    }),
  ]);
  return { oracleSqrt, poolSqrt: slot0[0], poolTick: slot0[1] };
}

async function ensureApprovals(ctx: Ctx): Promise<void> {
  for (const token of [ctx.cfg.key.currency0, ctx.cfg.key.currency1]) {
    if (token === zeroAddress) throw new Error("native currency pools are not supported by the flow-bot");
    const allowance = await ctx.pub.readContract({
      address: token,
      abi: erc20Abi,
      functionName: "allowance",
      args: [ctx.account.address, ctx.cfg.poolSwapTest],
    });
    if (allowance >= maxUint256 / 2n) continue;
    if (ctx.cfg.dryRun) {
      logLine("approve", { dryRun: true, token, spender: ctx.cfg.poolSwapTest });
      continue;
    }
    const hash = await ctx.wallet.writeContract({
      account: ctx.account,
      chain: unichainSepolia,
      address: token,
      abi: erc20Abi,
      functionName: "approve",
      args: [ctx.cfg.poolSwapTest, maxUint256],
    });
    const receipt = await ctx.pub.waitForTransactionReceipt({ hash });
    logLine("approve", { token, spender: ctx.cfg.poolSwapTest, txHash: hash, status: receipt.status });
  }
}

async function balanceOf(ctx: Ctx, token: Address): Promise<bigint> {
  return ctx.pub.readContract({ address: token, abi: erc20Abi, functionName: "balanceOf", args: [ctx.account.address] });
}

type SwapKind = "arb" | "noise";

interface SwapResult {
  kind: SwapKind;
  zeroForOne: boolean;
  amountIn: bigint;
  sqrtPriceLimitX96: bigint;
  dryRun: boolean;
  txHash?: Hex;
  status?: string;
  simulated?: "ok" | "skipped" | string;
  skipped?: string;
}

async function swap(
  ctx: Ctx,
  kind: SwapKind,
  zeroForOne: boolean,
  wantIn: bigint,
  sqrtPriceLimitX96: bigint,
): Promise<SwapResult> {
  const tokenIn = zeroForOne ? ctx.cfg.key.currency0 : ctx.cfg.key.currency1;
  const base = { kind, zeroForOne, sqrtPriceLimitX96, dryRun: ctx.cfg.dryRun };
  const bal = ctx.ephemeral ? wantIn : await balanceOf(ctx, tokenIn);
  const amountIn = wantIn < bal ? wantIn : bal;
  if (amountIn <= 0n) return { ...base, amountIn, skipped: "no balance of input token" };

  const args = [
    ctx.cfg.key,
    { zeroForOne, amountSpecified: -amountIn, sqrtPriceLimitX96 }, // negative = exact input
    { takeClaims: false, settleUsingBurn: false },
    "0x",
  ] as const;

  if (ctx.cfg.dryRun) {
    if (ctx.ephemeral) return { ...base, amountIn, simulated: "skipped" };
    try {
      await ctx.pub.simulateContract({
        account: ctx.account,
        address: ctx.cfg.poolSwapTest,
        abi: poolSwapTestAbi,
        functionName: "swap",
        args,
      });
      return { ...base, amountIn, simulated: "ok" };
    } catch (err) {
      return { ...base, amountIn, simulated: errorMessage(err) };
    }
  }

  const { request } = await ctx.pub.simulateContract({
    account: ctx.account,
    chain: unichainSepolia,
    address: ctx.cfg.poolSwapTest,
    abi: poolSwapTestAbi,
    functionName: "swap",
    args,
  });
  const txHash = await ctx.wallet.writeContract(request);
  const receipt = await ctx.pub.waitForTransactionReceipt({ hash: txHash });
  return { ...base, amountIn, txHash, status: receipt.status };
}

async function runTick(ctx: Ctx): Promise<void> {
  ctx.tick++;
  const before = await readPrices(ctx);
  if (before.poolSqrt === 0n) {
    logLine("tick", { n: ctx.tick, skipped: "pool not initialized", poolId: ctx.cfg.poolId });
    return;
  }
  const actions: SwapResult[] = [];

  const arb = planArb(before.poolSqrt, before.oracleSqrt, ctx.cfg.arbThresholdBps);
  if (arb) actions.push(await swap(ctx, "arb", arb.zeroForOne, ctx.cfg.arbMaxIn, arb.sqrtPriceLimitX96));

  let noiseRoll: number | null = null;
  if (ctx.cfg.noiseProb > 0) {
    noiseRoll = ctx.rng();
    if (noiseRoll < ctx.cfg.noiseProb) {
      // After a live arb, re-read the pool; in dry run assume the arb reached the oracle.
      const poolNow = arb ? (ctx.cfg.dryRun ? before.oracleSqrt : (await readPrices(ctx)).poolSqrt) : before.poolSqrt;
      const plan = planNoise({
        rng: ctx.rng,
        poolSqrt: poolNow,
        oracleSqrt: before.oracleSqrt,
        maxNoiseBps: ctx.cfg.maxNoiseBps,
        median0: ctx.cfg.noiseMedian,
        sigma: ctx.cfg.noiseSigma,
        max0: ctx.cfg.noiseMax,
      });
      if (plan) {
        // Size is in token0 units; when buying token0 the exact input is token1, converted at the oracle price.
        const conv = token0ToToken1(plan.amount0, before.oracleSqrt);
        const amountIn = plan.zeroForOne ? plan.amount0 : conv > 0n ? conv : 1n;
        actions.push(await swap(ctx, "noise", plan.zeroForOne, amountIn, plan.sqrtPriceLimitX96));
      }
    }
  }

  const after = ctx.cfg.dryRun || actions.length === 0 ? before : await readPrices(ctx);
  logLine("tick", {
    n: ctx.tick,
    dryRun: ctx.cfg.dryRun,
    oracleSqrtPriceX96: before.oracleSqrt,
    poolSqrtPriceX96: before.poolSqrt,
    poolTick: before.poolTick,
    oraclePriceRaw: sqrtPriceX96ToNumber(before.oracleSqrt),
    poolPriceRaw: sqrtPriceX96ToNumber(before.poolSqrt),
    deviationBps: signedDeviationBps(before.poolSqrt, before.oracleSqrt),
    afterDeviationBps: deviationBps(after.poolSqrt, after.oracleSqrt),
    noiseRoll,
    actions,
  });
}

async function main(): Promise<void> {
  const cfg = loadConfig();
  const { account, ephemeral } = signerFromEnv(cfg.dryRun);
  const transport = http(cfg.rpcUrl);
  const pub = createPublicClient({ chain: unichainSepolia, transport }) as PublicClient;
  const wallet = createWalletClient({ account, chain: unichainSepolia, transport });
  const chainId = await pub.getChainId();
  assertTestnet(chainId);
  if (chainId !== unichainSepolia.id) throw new Error(`RPC chain ${chainId} is not Unichain Sepolia (1301)`);

  const ctx: Ctx = { cfg, pub, wallet, account, ephemeral, rng: Math.random, tick: 0 };
  logLine("start", {
    bot: "flow",
    chainId,
    signer: ephemeral ? "ephemeral (dry run, no key)" : account.address,
    poolId: cfg.poolId,
    key: cfg.key,
    intervalSec: cfg.intervalSec,
    arbThresholdBps: cfg.arbThresholdBps,
    maxNoiseBps: cfg.maxNoiseBps,
    noiseProb: cfg.noiseProb,
    dryRun: cfg.dryRun,
  });
  if (!ephemeral) await ensureApprovals(ctx);

  let stopping = false;
  process.on("SIGINT", () => {
    stopping = true;
    logLine("stop", { reason: "SIGINT" });
    process.exit(0);
  });

  for (;;) {
    try {
      await runTick(ctx);
    } catch (err) {
      logLine("error", { n: ctx.tick, message: errorMessage(err) });
    }
    if (cfg.once || stopping) return;
    await new Promise((r) => setTimeout(r, cfg.intervalSec * 1000));
  }
}

main().catch((err: unknown) => {
  logLine("fatal", { message: errorMessage(err) });
  process.exit(1);
});
