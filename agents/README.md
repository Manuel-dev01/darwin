# Darwin agents

Off-chain TypeScript agents for Darwin on Unichain Sepolia (chain 1301):

- **flow-bot** (`src/flow-bot.ts`) keeps the testnet market alive and honest. It arbitrages the pool back to
  the oracle price and adds bounded random noise flow.
- **curator-bot** (`src/curator-bot.ts`) is an automated curator for `SignedRangeStrategy`. It signs EIP-712
  range updates and relays them on-chain.

Stack: TypeScript (strict, ESM), Node >= 22, pnpm, viem, vitest, tsx.

## Commands

```sh
pnpm install
pnpm typecheck        # tsc --noEmit
pnpm test             # vitest run
pnpm flow             # run the flow-bot
pnpm curator          # run the curator-bot
# from the repo root:
pnpm --dir agents flow
pnpm --dir agents curator
```

`DRY_RUN=1` logs every intended action and never sends a transaction. `ONCE=1` runs a single tick and exits.

## flow-bot

Every `INTERVAL_SEC` (default 30 s):

1. It reads the oracle price from the Darwin oracle adapter (`sqrtPriceX96()`, Chainlink-derived) and the pool price from
   the v4 StateView (`getSlot0(poolId)`).
2. **Arbitrage.** If |pool − oracle| > `ARB_THRESHOLD_BPS`, it swaps toward the oracle through `PoolSwapTest`
   with `sqrtPriceLimitX96 = oracle`. The swap is exact-input with a large amount (`ARB_MAX_IN`, capped at the
   wallet balance), so the price limit is what stops it at the oracle. `zeroForOne = pool > oracle`.
3. **Noise.** With probability `NOISE_PROB` it also sends a random-direction trade. The size is lognormal (median
   `NOISE_MEDIAN` token0 units, sigma `NOISE_SIGMA`, capped at `NOISE_MAX`). A price limit at ±`MAX_NOISE_BPS`
   around the oracle means the trade can never push the pool further than that. When the trade buys token0, its
   size is converted to a token1 exact input at the oracle price.
4. It logs one JSON line per tick: prices, deviation in bps, and each action with its tx hash or dry-run simulation result.

On startup it approves `maxUint256` of both tokens to `PoolSwapTest`, once per token. Pools that use native
currency (`address(0)`) are not supported.

## curator-bot

Every `INTERVAL_SEC` (default 300 s):

1. It samples the oracle tick (`getTickAtSqrtPrice(adapter.sqrtPriceX96())`, a bit-exact TickMath port) into a
   rolling history.
2. **Policy** (`src/lib/policy.ts`, pure):
   - **Base range.** Width is `clamp(k·σ, minWidth, maxWidth)`, aligned to `tickSpacing`. σ is the std-dev of
     recent tick changes, normalised per √s and scaled to the epoch. The range is centred on the oracle tick,
     aligned with floor division (toward −∞), and always contains it. Near the tick bounds the policy shrinks the
     width, and falls back to full range as a last resort.
   - **Limit range.** This is optional and one-sided, toward short-term momentum: above the oracle when it is
     rising, below when it is falling. Its near edge is within `maxOffset`. `limitLower == limitUpper` means no limit.
   - A TypeScript port of `Guardrails.checkProposal` checks every output before it is returned.
3. **Skip.** If the ranges did not change meaningfully (no edge moved by `MIN_MOVE_TICKS` or more, the limit did
   not appear or vanish, and the last update is still valid and well-centred), it does nothing. It also re-signs
   before the previous update's `validUntil` lapses.
4. **Sign and relay.**
   - `nonce = strategy.lastNonce(poolId) + 1`. The contract is the source of truth, and the local state is resynced from it.
   - `validUntil = now + VALIDITY_SEC`.
   - The bot signs `RangeUpdate` with EIP-712, then calls `submit(update, signature)` itself. Anyone could relay.
5. State (nonce, tick history, last submission) lives in `agents/.state/curator.json`, which is gitignored.

### EIP-712 schema (the Solidity side must match exactly)

```
domain: { name: "Darwin SignedRangeStrategy", version: "1", chainId: 1301, verifyingContract: <STRATEGY> }
RangeUpdate(bytes32 poolId,int24 baseLower,int24 baseUpper,int24 limitLower,int24 limitUpper,uint64 nonce,uint64 validUntil)
```

Test vector (`test/eip712.test.ts`, cross-checked with a Solidity computation):

| field | value |
| --- | --- |
| signer key | `0x…0a11ce` → `0xe05fcC23807536bEe418f142D19fa0d21BB0cfF7` |
| domain | chainId 1301, verifyingContract `0x000000000000000000000000000000000000dEaD` |
| message | poolId `bytes32(1)`, base (-600, 600), limit (60, 660), nonce 1, validUntil 2000000000 |
| typehash | `0x4750917ed301049c654a91b8c68a4c3a88aa7f9117af7253aa49b0ba23372383` |
| domain separator | `0x15eae8a2f76ad2ced6c12d954f0966758ce0ddcd6f6a46b998187876d734d37d` |
| digest | `0xf362352435638f09b0500f3c2526c1c5d96aa16be955a38cee7ec091fc2dbd2d` |

The same test also checks the contracts' pinned vector, `test/unit/strategies/signed_range_vector.json`
(verifyingContract `0x…DA2117`). It compares the struct hash
`0x0fbb1ffe…5f68d8`, the domain separator `0xd9c31d92…5e5ba0`, the digest `0x7efdee0c…86431f` and the
byte-identical deterministic signature. When that JSON file is present, the test also reads it directly.

## Environment

Both bots read `process.env`. If `ENV_FILE` is set, they first load that file (Node's `process.loadEnvFile`).
`.env.example` lists every name.

| var | bot | default | meaning |
| --- | --- | --- | --- |
| `ENV_FILE` | both | – | optional path of a dotenv file to load |
| `UNICHAIN_SEPOLIA_RPC_URL` | both | `https://sepolia.unichain.org` | RPC endpoint |
| `PRIVATE_KEY` | both | – | testnet-only signer. Optional with `DRY_RUN=1` (a throwaway in-memory key is used for address derivation) |
| `DRY_RUN` | both | off | `1` = log actions, send nothing |
| `ONCE` | both | off | `1` = one tick then exit |
| `TOKEN0`, `TOKEN1` | both | – | pool currencies (sorted) |
| `FEE` | both | `0x800000` | pool fee (dynamic-fee flag) |
| `TICK_SPACING` | both | `60` | pool tick spacing |
| `HOOK` | both | – | DarwinHook address |
| `POOL_ID` | both | computed | optional, must equal `keccak256(abi.encode(key))` |
| `ORACLE_ADAPTER` | both | – | Darwin oracle adapter |
| `INTERVAL_SEC` | both | 30 (flow) / 300 (curator) | tick interval |
| `STATE_VIEW` | flow | `0xc199…6222` | v4 StateView |
| `POOL_SWAP_TEST` | flow | `0x9140…99a4` | v4 PoolSwapTest router |
| `ARB_THRESHOLD_BPS` | flow | `10` | arbitrage trigger |
| `ARB_MAX_IN` | flow | `1e30` | exact-input amount for arbitrage (capped at balance) |
| `NOISE_PROB` | flow | `0.5` | per-tick noise probability |
| `NOISE_MEDIAN` | flow | `1e15` | lognormal median, token0 raw units |
| `NOISE_SIGMA` | flow | `1.0` | lognormal sigma |
| `NOISE_MAX` | flow | `20 × median` | max noise size, token0 raw units |
| `MAX_NOISE_BPS` | flow | `30` | max distance from the oracle that noise may push |
| `STRATEGY` | curator | – | SignedRangeStrategy address (EIP-712 verifyingContract) |
| `CHAIN_ID` | curator | `1301` | EIP-712 chainId. Must match the RPC |
| `VALIDITY_SEC` | curator | `3600` | `validUntil = now + VALIDITY_SEC` |
| `MIN_WIDTH`, `MAX_WIDTH`, `MAX_OFFSET` | curator | `120`, `20000`, `1200` | guardrails. Must match the pool config |
| `K_SIGMA` | curator | `4` | base width = k·σ |
| `EPOCH_SEC` | curator | `INTERVAL_SEC` | σ horizon |
| `FALLBACK_WIDTH` | curator | `20 × tickSpacing` | width before σ is available |
| `MOMENTUM_WINDOW` | curator | `6` | samples used for momentum |
| `MOMENTUM_MIN_TICKS` | curator | `tickSpacing` | minimum drift for a limit range |
| `LIMIT_GAP_SIGMA` | curator | `0.5` | limit near-edge gap = this × σ (≤ maxOffset) |
| `LIMIT_WIDTH_FRACTION` | curator | `0.5` | limit width as a fraction of base width |
| `MIN_MOVE_TICKS` | curator | `2 × tickSpacing` | edge move that counts as a change |
| `HISTORY_MAX` | curator | `48` | samples kept |
| `STATE_FILE` | curator | `agents/.state/curator.json` | state path |

## Safety

- **Testnets only.** Both bots refuse to start unless the RPC reports chain 1301 or 11155111. Today they target
  1301 only.
- Use a dedicated, testnet-only key. It is never logged or written to disk. Keep it in `agents/.env`
  (gitignored) or in a file outside the repo passed with `ENV_FILE`.
- Every transaction is simulated (`simulateContract`) before it is sent.
- `DRY_RUN=1` works without `PRIVATE_KEY`. It still reads chain state, so it needs the contract addresses.

## Layout

```
src/flow-bot.ts        flow-bot entry
src/curator-bot.ts     curator entry
src/lib/price.ts       exact sqrtPriceX96 math, TickMath port, deviation/limits, lognormal sampler, poolId
src/lib/policy.ts      range policy + Guardrails port
src/lib/eip712.ts      domain/types, digest, sign/recover
src/lib/state.ts       curator state file
src/lib/config.ts      env parsing, signer, testnet guard
src/lib/abis.ts        minimal ABIs
test/*.test.ts         vitest suites (TickMath/poolId/EIP-712 vectors from Solidity, policy property test)
```
