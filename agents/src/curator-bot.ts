/**
 * Darwin agent curator for SignedRangeStrategy.
 *
 * Every INTERVAL_SEC it samples the oracle tick, runs the range policy (volatility-sized base around the oracle,
 * optional momentum-skewed limit), and when the ranges changed meaningfully it signs an EIP-712 RangeUpdate and
 * relays it to the strategy's `submit`. Nonces resync from the contract's `lastNonce(poolId)` each run.
 */
import { createPublicClient, createWalletClient, http, type Address, type Hex, type PublicClient } from "viem";
import { unichainSepolia } from "viem/chains";
import { oracleAdapterAbi, signedRangeStrategyAbi } from "./lib/abis.js";
import {
  DEFAULTS,
  address,
  assertTestnet,
  flag,
  int,
  loadEnvFile,
  num,
  poolIdFromEnv,
  poolKeyFromEnv,
  signerFromEnv,
  str,
} from "./lib/config.js";
import { buildDomain, digest, signRangeUpdate, toSubmitTuple, type RangeUpdate } from "./lib/eip712.js";
import { errorMessage, logLine } from "./lib/log.js";
import {
  computeRanges,
  defaultPolicyParams,
  rangesChangedMeaningfully,
  validateGuardrailParams,
  type GuardrailParams,
  type PolicyParams,
} from "./lib/policy.js";
import { getTickAtSqrtPrice } from "./lib/price.js";
import {
  DEFAULT_STATE_FILE,
  emptyPoolState,
  nextNonce,
  pushSample,
  readState,
  stateKey,
  writeState,
} from "./lib/state.js";

interface CuratorConfig {
  rpcUrl: string;
  chainId: number;
  strategy: Address;
  oracleAdapter: Address;
  poolId: Hex;
  guardrails: GuardrailParams;
  policy: PolicyParams;
  intervalSec: number;
  validitySec: number;
  minMoveTicks: number;
  historyMax: number;
  stateFile: string;
  dryRun: boolean;
  once: boolean;
}

function loadConfig(): CuratorConfig {
  loadEnvFile();
  const key = poolKeyFromEnv();
  const intervalSec = int("INTERVAL_SEC", 300);
  const guardrails: GuardrailParams = {
    tickSpacing: key.tickSpacing,
    minWidth: int("MIN_WIDTH", 120),
    maxWidth: int("MAX_WIDTH", 20000),
    maxOffset: int("MAX_OFFSET", 1200),
  };
  validateGuardrailParams(guardrails);
  const defaults = defaultPolicyParams(key.tickSpacing, intervalSec);
  const policy: PolicyParams = {
    k: num("K_SIGMA", defaults.k),
    epochSec: int("EPOCH_SEC", defaults.epochSec),
    fallbackWidth: int("FALLBACK_WIDTH", defaults.fallbackWidth),
    momentumWindow: int("MOMENTUM_WINDOW", defaults.momentumWindow),
    momentumMinTicks: int("MOMENTUM_MIN_TICKS", defaults.momentumMinTicks),
    limitGapSigma: num("LIMIT_GAP_SIGMA", defaults.limitGapSigma),
    limitWidthFraction: num("LIMIT_WIDTH_FRACTION", defaults.limitWidthFraction),
  };
  return {
    rpcUrl: str("UNICHAIN_SEPOLIA_RPC_URL", DEFAULTS.RPC_URL),
    chainId: int("CHAIN_ID", 1301),
    strategy: address("STRATEGY"),
    oracleAdapter: address("ORACLE_ADAPTER"),
    poolId: poolIdFromEnv(key),
    guardrails,
    policy,
    intervalSec,
    validitySec: int("VALIDITY_SEC", 3600),
    minMoveTicks: int("MIN_MOVE_TICKS", 2 * key.tickSpacing),
    historyMax: int("HISTORY_MAX", 48),
    stateFile: str("STATE_FILE", DEFAULT_STATE_FILE),
    dryRun: flag("DRY_RUN"),
    once: flag("ONCE"),
  };
}

async function main(): Promise<void> {
  const cfg = loadConfig();
  const { account, ephemeral } = signerFromEnv(cfg.dryRun);
  const transport = http(cfg.rpcUrl);
  const pub = createPublicClient({ chain: unichainSepolia, transport }) as PublicClient;
  const wallet = createWalletClient({ account, chain: unichainSepolia, transport });
  const rpcChainId = await pub.getChainId();
  assertTestnet(rpcChainId);
  if (rpcChainId !== cfg.chainId) throw new Error(`RPC chain ${rpcChainId} != CHAIN_ID ${cfg.chainId}`);

  const domain = buildDomain(cfg.chainId, cfg.strategy);
  const key = stateKey(cfg.strategy, cfg.poolId);
  logLine("start", {
    bot: "curator",
    chainId: rpcChainId,
    signer: ephemeral ? "ephemeral (dry run, no key)" : account.address,
    strategy: cfg.strategy,
    poolId: cfg.poolId,
    guardrails: cfg.guardrails,
    policy: cfg.policy,
    intervalSec: cfg.intervalSec,
    validitySec: cfg.validitySec,
    dryRun: cfg.dryRun,
  });

  let n = 0;
  const runOnce = async (): Promise<void> => {
    n++;
    const state = readState(cfg.stateFile);
    const ps = state.pools[key] ?? emptyPoolState();
    const now = Math.floor(Date.now() / 1000);

    const oracleSqrt = await pub.readContract({
      address: cfg.oracleAdapter,
      abi: oracleAdapterAbi,
      functionName: "sqrtPriceX96",
    });
    const oracleTick = getTickAtSqrtPrice(oracleSqrt);
    const maxAge = Math.max(cfg.historyMax * cfg.intervalSec * 2, 3600);
    ps.history = pushSample(ps.history, { t: now, tick: oracleTick }, cfg.historyMax, maxAge);

    const result = computeRanges({ oracleTick, history: ps.history, guardrails: cfg.guardrails, params: cfg.policy });
    const persist = () => {
      state.pools[key] = ps;
      writeState(cfg.stateFile, state);
    };
    if (!result) {
      persist();
      logLine("tick", { n, oracleTick, skipped: "oracle tick outside usable range" });
      return;
    }

    const prev = ps.lastSubmitted;
    const expiring = prev !== null && BigInt(now + cfg.intervalSec) >= BigInt(prev.validUntil);
    const changed = rangesChangedMeaningfully(prev, result.ranges, oracleTick, cfg.guardrails, cfg.minMoveTicks);
    if (!changed && !expiring) {
      persist();
      logLine("tick", { n, oracleTick, ranges: result.ranges, meta: result.meta, skipped: "no meaningful change" });
      return;
    }

    const onchainLast = await pub.readContract({
      address: cfg.strategy,
      abi: signedRangeStrategyAbi,
      functionName: "lastNonce",
      args: [cfg.poolId],
    });
    const nonce = nextNonce(onchainLast);
    const localLast = BigInt(ps.lastNonce);
    const update: RangeUpdate = {
      poolId: cfg.poolId,
      ...result.ranges,
      nonce,
      validUntil: BigInt(now + cfg.validitySec),
    };
    const signature = await signRangeUpdate(account, domain, update);
    const fields = {
      n,
      oracleTick,
      ranges: result.ranges,
      meta: result.meta,
      nonce,
      onchainLastNonce: onchainLast,
      nonceResynced: localLast !== onchainLast,
      validUntil: update.validUntil,
      digest: digest(domain, update),
      reason: changed ? "ranges changed" : "previous update expiring",
    };

    if (cfg.dryRun) {
      persist(); // history only; nonce and lastSubmitted are untouched in dry run
      logLine("tick", { ...fields, dryRun: true, action: "would submit" });
      return;
    }

    const { request } = await pub.simulateContract({
      account,
      chain: unichainSepolia,
      address: cfg.strategy,
      abi: signedRangeStrategyAbi,
      functionName: "submit",
      args: [toSubmitTuple(update), signature],
    });
    const txHash = await wallet.writeContract(request);
    const receipt = await pub.waitForTransactionReceipt({ hash: txHash });
    if (receipt.status === "success") {
      ps.lastNonce = nonce.toString();
      ps.lastSubmitted = { ...result.ranges, validUntil: update.validUntil.toString(), txHash, nonce: nonce.toString() };
    }
    persist();
    logLine("tick", { ...fields, action: "submitted", txHash, status: receipt.status });
  };

  process.on("SIGINT", () => {
    logLine("stop", { reason: "SIGINT" });
    process.exit(0);
  });

  for (;;) {
    try {
      await runOnce();
    } catch (err) {
      logLine("error", { n, message: errorMessage(err) });
    }
    if (cfg.once) return;
    await new Promise((r) => setTimeout(r, cfg.intervalSec * 1000));
  }
}

main().catch((err: unknown) => {
  logLine("fatal", { message: errorMessage(err) });
  process.exit(1);
});
