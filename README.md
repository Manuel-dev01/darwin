# Darwin

> Curators compete on the same tape. The pool keeps score. Capital follows proven skill.

[![CI](https://github.com/Manuel-dev01/darwin/actions/workflows/test.yml/badge.svg)](https://github.com/Manuel-dev01/darwin/actions/workflows/test.yml)
· **Live app: https://darwin-hook.vercel.app** · Unichain Sepolia · hook source-verified on
[Uniscan](https://sepolia.uniscan.xyz/address/0x9797C655b26F5Fe344F7119342bcABb6B89c38C0#code)

Darwin is a Uniswap v4 hook that runs a tournament of liquidity curators inside a single pool. Every curator manages a
"sleeve" of the same depositors' capital, trades against the same swaps, and is scored every epoch against a Chainlink
price. A no-regret allocator moves capital toward the curators that beat holding and away from the ones that don't.
New curators paper-trade on a dust position until they prove themselves. Capital moves between curators as ERC-6909
claims, without a single token transfer, and Reactive Network runs the epochs with no keeper and no manual calls.

## Contents

- [The problem](#the-problem)
- [How Darwin works](#how-darwin-works)
- [Who it is for](#who-it-is-for)
- [Try it in five minutes](#try-it-in-five-minutes)
- [Live deployment](#live-deployment)
- [Partner integrations](#partner-integrations)
- [Uniswap v4 features used](#uniswap-v4-features-used)
- [Evidence](#evidence)
- [Research: a 30-day replay on real prices](#research-a-30-day-replay-on-real-prices)
- [Repository map](#repository-map)
- [Build, test and run](#build-test-and-run)
- [Security model and known limits](#security-model-and-known-limits)
- [Documentation](#documentation)

## The problem

Liquidity curation runs on self-reported numbers. Every manager trades in their own pool, over their own window, against
a baseline they chose, so track records can't be compared. Nothing takes capital away from a manager who keeps losing it.
Vaults that let outsiders manage money either trust a whitelist or let anyone in with no record. And the most ambitious
v4 liquidity manager so far, Bunni v2, lost $8.4M to a rounding bug in its withdrawal accounting.

Darwin puts every curator on the same tape and lets the pool keep score:

- **Comparable.** One pool, one price path, one oracle, one formula: a sleeve's value against holding its own epoch-start
  tokens, both marked to Chainlink. Pool-price manipulation cannot move a score.
- **Accountable.** Weight follows measured excess return. Performance fees are charged only above holding and a
  high-water mark, vest over 24 epochs, and are clawed back by later losses.
- **Open, but earned.** Anyone can register a strategy contract. It paper-trades on probation until its score, after a
  20% haircut, beats the passive benchmark's.
- **Provable accounting.** Ledgers in exact claim units, every rounding step in the vault's favour, 13 invariants and a
  Bunni-class fuzz of 10,000 tiny withdrawals.

## How Darwin works

```mermaid
flowchart LR
    D[Depositors] -- "deposit any mix<br/>withdraw in kind" --> H
    C[Curators<br/>strategy contracts, EIP-712 agents] -- "register + stake" --> H
    T[Traders] -- swaps --> PM[(Uniswap v4<br/>PoolManager)]
    PM -- "beforeSwap / afterSwap" --> H["DarwinHook<br/>one pool, many sleeves"]
    H -- "EpochDue event" --> R[Reactive RSC<br/>on Lasna]
    R -- "callback: settle, reallocate" --> H
    O[Chainlink<br/>ETH/USD, USDC/USD] -- mark --> H
    H -- "ERC-6909 claims only" --> PM
```

1. **Compete.** Each curator runs a hook-owned liquidity sleeve in one hook-exclusive pool. A curator is a strategy
   contract that answers `proposeRanges(poolId, oracleTick, poolTick, tickSpacing)`. The hook enforces width, offset and
   value guardrails on every placement.
2. **Score.** Every 30-minute epoch, each sleeve is marked to Chainlink and compared with holding the tokens it started
   the epoch with: `r = (V1 − H1) / V0`.
3. **Allocate.** A Hedge (multiplicative-weights) allocator moves weight toward sleeves with positive excess return. An
   exploration floor lets any sleeve earn its way back, and a passive full-range benchmark always holds a share.
4. **Automate.** A swap past the epoch boundary emits `EpochDue`. Darwin's Reactive Smart Contract reacts and calls back
   to settle and reallocate. Deposits and settlement wait whenever the pool is more than 1% from Chainlink (spot or
   5-minute TWAP). Withdrawals never touch the oracle and never wait.

The full design, with an epoch traced end to end, the accounting model, probation and every safety rail, is in
[ARCHITECTURE.md](ARCHITECTURE.md).

## Who it is for

| | Today | With Darwin |
|---|---|---|
| **Depositors** | Pick one manager on their own reported numbers, and move the money by hand when they disappoint. | One deposit spreads across every curator in the pool, and capital moves to the ones that measurably beat holding, every epoch, by itself. Fees are paid only on value above holding and a high-water mark, and are clawed back by later losses. Withdrawals never depend on the oracle. |
| **Curators** | Need a whitelist, a brand or a track record nobody can verify to manage outside capital. | Anyone can register a strategy contract or an off-chain agent that signs its ranges. The pool keeps a record nobody can fake, scored at the oracle on the same tape as everyone else. Probation costs depositors nothing: a newcomer trades on paper until it has earned real capital. |
| **Uniswap v4** | Liquidity managers fragment liquidity across their own pools and vaults, each with its own accounting. | Many managers share one hook-exclusive pool, so liquidity stays concentrated and depth is shared. Capital moves between them as ERC-6909 claims, which is cheaper than any ERC-20 settlement (below). The scoring rule, value against holding at the oracle, is a standard any v4 liquidity manager can be measured by. |

What it is not, yet: a proven way to beat an equal split for depositors (our replay says so, see [Research](#research-a-30-day-replay-on-real-prices)),
audited, or on mainnet.

## Try it in five minutes

Everything below runs on testnet with free test tokens.

| Step | Where | What you'll see |
|---|---|---|
| 1. The idea in 60 seconds | [darwin-hook.vercel.app](https://darwin-hook.vercel.app) | A scroll-driven 3D walk-through. Its last chapter ranks the towers by the live weights. |
| 2. The live pool | [/app](https://darwin-hook.vercel.app/app) | The current epoch and its countdown, vault value, share price, the curator-voted fee, oracle status and allocation. |
| 3. Who is winning | [/app/leaderboard](https://darwin-hook.vercel.app/app/leaderboard) | Every curator with the benchmark pinned: weight, capital, excess return, faults, fee, stake and trend. |
| 4. Proof that Reactive runs it | [/app/epochs](https://darwin-hook.vercel.app/app/epochs) | Every settlement with its callback txs and the blocks from trigger to settlement. Two checks are read from each receipt: sent through Reactive's callback proxy, and zero ERC-20 transfers. |
| 5. One curator up close | [/app/curator/1](https://darwin-hook.vercel.app/app/curator/1) | Its live ranges against the pool and Chainlink prices, return per epoch, capital over time and fee escrow. |
| 6. Be a depositor | [/app/vault](https://darwin-hook.vercel.app/app/vault) | Connect a wallet on Unichain Sepolia, mint test dWETH/dUSDC, deposit any mix, withdraw in kind. |
| 7. Be a curator | [/app/curate](https://darwin-hook.vercel.app/app/curate) | Register a strategy (a deployed reference strategy is one click), stake and set a fee, then follow the probation tracker. |
| 8. Check it on-chain | [Uniscan](https://sepolia.uniscan.xyz/address/0x9797C655b26F5Fe344F7119342bcABb6B89c38C0) · [Reactive Lasna](https://lasna.reactscan.net/address/0x77D268ce650027b0c00afE0cc6923d342fC1ddDF) | The verified hook source and the RSC. |
| 9. Run the proofs | this repo | `forge test` ([below](#build-test-and-run)). The browser sweep and wallet E2E are in [frontend/e2e](frontend/e2e). |

Steps 6 and 7 need a little Unichain Sepolia ETH for gas ([faucets](https://docs.unichain.org/docs/tools/faucets); it
can also be bridged from Sepolia ETH). Test tokens are minted in the app.

## Live deployment

Unichain Sepolia (chain 1301). Every contract is source-verified on Uniscan. The full list, including linked libraries,
strategies and test tokens, is in [deployments/1301.json](deployments/1301.json).

| Contract | Address |
|---|---|
| DarwinHook (flags `0x38C0`) | [`0x9797C655b26F5Fe344F7119342bcABb6B89c38C0`](https://sepolia.uniscan.xyz/address/0x9797C655b26F5Fe344F7119342bcABb6B89c38C0#code) |
| DarwinExtension | `0x6075029297dfCB7835d1a75f6a675D25014994da` |
| DarwinLens | `0x22cC2625370f849E30BF8812732Dc417FE087513` |
| ChainlinkOracleAdapter (ETH/USD, USDC/USD) | `0x86453aC89b5ad066de37152Aa25A020693CE48eb` |
| DarwinCallbackReceiver | `0x96F4cdfd1268cB86B9151c6Ec5c2cFA3958c07B4` |
| DarwinReactive (Reactive Lasna, 5318007) | [`0x77D268ce650027b0c00afE0cc6923d342fC1ddDF`](https://lasna.reactscan.net/address/0x77D268ce650027b0c00afE0cc6923d342fC1ddDF) |

The live pool's curators are:
- a passive full-range benchmark;
- VolBand, whose range width follows realised volatility;
- Momentum Skew;
- Mean Revert;
- Signed Range Agent, an off-chain agent that signs its ranges with EIP-712. It entered on probation, paper-traded for
  6 epochs, beat the benchmark after the 20% haircut, and was **promoted to live capital by the Reactive-run settlement
  of epoch 8** ([`0x9783149a…ad91`](https://sepolia.uniscan.xyz/tx/0x9783149a33960c12d310a5f63b18e9b0bdba321d8e7f3d816b3d874097c0ad91),
  `SleevePromoted`, zero ERC-20 transfers).

The pool trades freely mintable test tokens (dWETH/dUSDC) at the live Chainlink price. Trading flow comes from our flow
bot, because testnet pools have none.

**Every epoch of this deployment so far (69 by 2026-12-03) was settled by Reactive, with zero ERC-20 transfers.**
Each settlement is three callbacks: settle, then two reallocation batches. The first four:

| Epoch | Trigger: a swap emits `EpochDue` | Settle callback | Reallocation callbacks | Gas, all callbacks |
|---|---|---|---|---|
| 1 | [`0xd07faf9c…57ff`](https://sepolia.uniscan.xyz/tx/0xd07faf9cc3565a4c97904d38547111f394dceda9104539ad1080d192597657ff) | [`0x74ba5505…a4eb`](https://sepolia.uniscan.xyz/tx/0x74ba55055ddeefa56f88754aa5f62f7228d7cb5a002ef01296c46ba804c8a4eb) | [`0x1401ebe1…6d11`](https://sepolia.uniscan.xyz/tx/0x1401ebe1ab3877136a3af9e96c3605beb547066f2e1b717e5c79ef5579606d11), [`0x31901764…f9f2`](https://sepolia.uniscan.xyz/tx/0x31901764b84918a66669abacc8f0fbc989a0e8094f810fdcb7084b0e43c7f9f2) | 1.70M |
| 2 | [`0x28ba0ebd…0f5d`](https://sepolia.uniscan.xyz/tx/0x28ba0ebdcf2f62986441c29b84c141efd1eb9f2186874d19410aee297fe30f5d) | [`0xa865250c…10b9`](https://sepolia.uniscan.xyz/tx/0xa865250cd3b41cc327b0f383d71aad05c799291ef15d40ffb7198ab96bfa10b9) | [`0x0d655e16…07ce`](https://sepolia.uniscan.xyz/tx/0x0d655e1671421ce8317d5664b7ef9180b358c8d927f56a0596543292ac4b07ce), [`0xd514fda8…64ec`](https://sepolia.uniscan.xyz/tx/0xd514fda82c7eb0c26b724d96527f4bf4839b80d072d54285936bec4c837b64ec) | 2.57M |
| 3 | [`0x5aa0894d…6df4`](https://sepolia.uniscan.xyz/tx/0x5aa0894de0aa3587073638f773550c02e80922779995103b8dbb11f51e5b6df4) | [`0xfe884b2a…0795`](https://sepolia.uniscan.xyz/tx/0xfe884b2a9a580ea54e9d12e32203b40a045a7d3fef49820b032be7541cd70795) | [`0x4f5f7de3…f783`](https://sepolia.uniscan.xyz/tx/0x4f5f7de38c4e59a1bdcd2d86a3c3f8fe533037019b27df6ca32627439dacf783), [`0x63df0fab…1329`](https://sepolia.uniscan.xyz/tx/0x63df0fab5372117abbdfde509ab9b608fa6395bd9f42ba134cef66aaa6e21329) | 2.32M |
| 4 | [`0x64afd94f…01a9`](https://sepolia.uniscan.xyz/tx/0x64afd94f6f8cd12be5468f332010ee8c5d595fa4558f8603f8115757bc7601a9) | [`0xc1c2da71…e4b5`](https://sepolia.uniscan.xyz/tx/0xc1c2da71958d088315d94cd877c46acc9f5492941c6267c2c5ebdc1de409e4b5) | [`0x3b893b14…a5e0`](https://sepolia.uniscan.xyz/tx/0x3b893b14f260b27dcd7ac52df3de5d7d6b628c69cbde719a4cd698ec7fada5e0), [`0xc8c4dc67…ac4e`](https://sepolia.uniscan.xyz/tx/0xc8c4dc67b8a573e45e44daa018037dca1226f077bdc6bb8c53c83a393c68ac4e) | 2.40M |

The live feed at [/app/epochs](https://darwin-hook.vercel.app/app/epochs) extends this table as epochs settle.

## Partner integrations

Every integration below is a real code path with tests and testnet transactions. Line numbers are for the current
`main`.

### Reactive Network: epoch automation

| What | Where |
|---|---|
| The RSC subscribes to the hook's `EpochDue`, `ReallocationStep` and `SleeveOutOfRange`, and to Chainlink's `AnswerUpdated` | [`src/reactive/DarwinReactive.sol:176-181`](src/reactive/DarwinReactive.sol#L176-L181) |
| `react()` routes each log to a callback, with throttles | [`src/reactive/DarwinReactive.sol:190`](src/reactive/DarwinReactive.sol#L190) |
| `_request()` emits the cross-chain `Callback` with a gas limit per action | [`src/reactive/DarwinReactive.sol:269`](src/reactive/DarwinReactive.sol#L269) |
| On Unichain, `onEpochDue` runs `settleEpoch` and the first reallocation batch, each in `try/catch` | [`src/reactive/DarwinCallbackReceiver.sol:113-116`](src/reactive/DarwinCallbackReceiver.sol#L113-L116) |
| `onReallocate`, `onOutOfRange` (→ `rebalanceSleeve`) and `onOracleMove` | [`src/reactive/DarwinCallbackReceiver.sol:127-171`](src/reactive/DarwinCallbackReceiver.sol#L127-L171) |
| The hook side: `EpochDue`, and a re-nudge every 15 minutes, from `afterSwap` | [`src/DarwinHook.sol:131-141`](src/DarwinHook.sol#L131-L141) |
| Tests | `test/unit/reactive/` (RSC and receiver), `test/integration/ReceiverHook.t.sol` (receiver against the real hook), `test/gas/EpochGas.t.sol` (a full pool's epoch fits a 3M-gas callback) |
| Testnet evidence | the four settled epochs in [Live deployment](#live-deployment) |

### Chainlink: the price every score and deposit is marked at

| What | Where |
|---|---|
| Two-feed adapter (ETH/USD ÷ USDC/USD) to a pool `sqrtPriceX96`, with per-feed staleness, sanity checks and an optional L2 sequencer gate | [`src/oracle/ChainlinkOracleAdapter.sol:104-134`](src/oracle/ChainlinkOracleAdapter.sol#L104-L134) |
| Sleeves marked to the oracle price for scoring | [`src/libraries/MarkToOracle.sol:70`](src/libraries/MarkToOracle.sol#L70) |
| Spot and 5-minute TWAP gate against the oracle, for deposits and settlement | [`src/libraries/TapeLogic.sol:33-46`](src/libraries/TapeLogic.sol#L33-L46) |
| Deposits valued at the oracle | [`src/modules/VaultModule.sol:42`](src/modules/VaultModule.sol#L42) |
| Tests | `test/unit/ChainlinkOracleAdapter.t.sol`, `test/integration/ChainlinkVault.t.sol`, `test/fork/ChainlinkFork.t.sol` (live feed reads) |
| Testnet evidence | every settlement above is marked at the live Chainlink price |

### Unichain: where it runs

| What | Where |
|---|---|
| The hook is deployed and verified on Unichain Sepolia. It writes the price tape in `beforeSwap`, and the keeper nudges and the range sentinel run in `afterSwap`. | [`src/DarwinHook.sol:117-141`](src/DarwinHook.sol#L117-L141) |
| Fork tests against the live deployment | `test/fork/LiveDeployment.t.sol` |

## Uniswap v4 features used

| Feature | How Darwin uses it | Where |
|---|---|---|
| Hook-exclusive pool | `beforeAddLiquidity` always reverts. The hook's own adds skip it, so every position belongs to a sleeve. | [`src/DarwinHook.sol:106`](src/DarwinHook.sol#L106) |
| ERC-6909 claims and flash accounting | Deposits, settlement, reallocation and rebalances each run inside one `unlock`. Every currency is net-settled once, and capital moves between curators as claims: 14–33% cheaper than ERC-20 settlement ([Evidence](#evidence)). | [`src/modules/VaultModule.sol:62`](src/modules/VaultModule.sol#L62), [`src/modules/EpochModule.sol:82`](src/modules/EpochModule.sol#L82) |
| Salted positions | `salt = sleeveId`, so the PoolManager attributes fees to each curator exactly, even on identical ranges | [`src/libraries/SleeveLogic.sol:30-65`](src/libraries/SleeveLogic.sol#L30-L65) |
| Dynamic LP fee | Curators vote, and at settlement the fee moves to the weight-weighted median | [`src/modules/EpochModule.sol:59`](src/modules/EpochModule.sol#L59) |
| `beforeSwap` / `afterSwap` | A per-block price tape (TWAP and realised volatility, which strategies read), epoch nudges and an out-of-range sentinel | [`src/DarwinHook.sol:117-141`](src/DarwinHook.sol#L117-L141) |
| Vault shares as ERC-6909 | Share id `uint256(poolId)`, with a virtual offset against inflation attacks | `src/modules/VaultModule.sol`, `src/libraries/ShareMath.sol` |

## Evidence

**Tests**, counted as test functions per suite:

| Suite | Tests | What it proves |
|---|---|---|
| Unit | 214 | Every library and module: share math, guardrails, the Hedge allocator, fees, probation, the tape, the oracle adapter, the Reactive contracts |
| Integration | 152 | The real hook on a real PoolManager: deposits, withdrawals, epochs end to end, probation and promotion, fees and clawback, the Reactive receiver |
| Invariant | 13 invariants + the tiny-withdrawal fuzz | Claim solvency, position mirror, share conservation, weights, no free lunch, withdraw fairness, rebalance loss, exclusivity, epoch order, probation dust, registry, custody, and that flows never move a score. CI runs 512 × 100. |
| Fork | 9 | Against the live Unichain Sepolia deployment and the live Chainlink feeds |
| Gas | 10 | Swap overhead, a full pool's epoch inside one 3M-gas Reactive callback, and claims-only settlement against two ERC-20 baselines |
| Replay | 5 | 30 days of real ETH prices through the real hook ([below](#research-a-30-day-replay-on-real-prices)) |
| Agents (TypeScript) | 52 | EIP-712 signing, the range policy, flow-bot pricing |
| Frontend (TypeScript) | 18 | Math mirrors, event derivation, error decoding. There is also a Playwright sweep of every screen and a wallet E2E against the hosted app. |

There are 39 fuzz tests. They include the Bunni-class case in `test/invariant/TinyWithdraw.t.sol`: 10,000 dust
withdrawals and deposits against live positions with accrued fees.

**Coverage** of `src/` (all 29 files, including the via-IR hook): **97.5% lines, 96.5% statements, 89.2% branches,
100% functions.**

**Gas:**

- Swap overhead against a hookless pool with identical liquidity: +16.9k gas (same block), +25.2k (new block).
- A full pool's epoch (settle and reallocate) fits one 3M-gas Reactive callback: 2.44M measured (`test/gas/EpochGas.t.sol`).
- **Claims-only reallocation** against ERC-20 settlement, on the canonical v4 PoolManager
  ([`test/gas/ClaimsVsErc20.t.sol`](test/gas/ClaimsVsErc20.t.sol)). Capital moves between curators' salted positions
  inside one `unlock`. The liquidity changes are identical in all three columns, so the difference is settlement alone:

  | Moves in one reallocation | Darwin: ERC-6909 claims | ERC-20, settled once per currency | ERC-20, settled per move (a vault per manager) |
  |---|---|---|---|
  | 1 | **153,691** | 175,018 (+14%) | 188,550 (+23%) |
  | 4 | **413,952** | 435,279 (+5%) | 552,328 (+33%) |

  Claims save a fixed ~21k gas per reallocation against the best ERC-20 design, and ~35k gas per move against separate
  vaults per manager, and they move no ERC-20 at all (asserted). The test tokens are plain solmate ERC-20s; tokens with
  costlier transfers, such as proxied stablecoins, widen the gap.

**Static analysis:** Slither 0.11.6 over `src/` (134 contracts, 64 detectors) reports **no high-impact findings**. All 52
medium findings were triaged by hand and are by design:
- 24 unused return values: tuples read in part on purpose, such as `getSlot0` and `latestRoundData`.
- 19 uninitialised locals: accumulators, counters and flags that start at zero, each assigned on every path that reads it.
- 8 divide-before-multiply: 7 are deliberate tick-spacing snapping (`tick / spacing * spacing`), and 1 is the TWAP
  interpolation in `Tape.observe`, the same integer pattern as Uniswap v3's `Oracle.sol`.
- 1 strict equality: an enum comparison (`phase == Active`), not a balance check.

**Size:** DarwinHook is 19,344 bytes, under the 24,576-byte limit. The cold path lives in `DarwinExtension`, which the
hook's `fallback` reaches by `DELEGATECALL`.

## Research: a 30-day replay on real prices

We replayed 30 days of real 5-minute ETH/USD prices through the actual hook and PoolManager. The settings were frozen
before the unseen windows were run. The full method, tables and data are in [test/sim/RESULTS.md](test/sim/RESULTS.md),
and the web app's [research page](https://darwin-hook.vercel.app/research) shows the same results.

- **Scores are accurate.** Summed epoch scores track the vault's true markout within 25 bps on the training runs
  (+458 against +483 bps).
- **Capital leaves a losing curator.** On unseen data, a curator built to lose ends with 2.2% of capital, against 20.2%
  under the earlier settings.
- **It does not beat an equal split on depositor returns.** Equal weights did better in all four holdout runs, and
  RESULTS.md explains why: concentrating capital in the best curator dilutes that curator's fees. Darwin makes no
  return claims.

## Repository map

```
src/
  DarwinHook.sol            the hook: callbacks, deposit, withdraw, rebalance, settle, reallocate, tape views
  DarwinExtension.sol       cold path by DELEGATECALL: config, registration, curator console, views
  modules/                  DarwinState (all storage, events, errors), VaultModule, SleeveModule, EpochModule
  libraries/                linked logic: Sleeve, Vault, Epoch, Probation, Fee, Tape, HedgeAllocator, Guardrails, ...
  oracle/                   ChainlinkOracleAdapter
  reactive/                 DarwinReactive (Lasna RSC), DarwinCallbackReceiver (Unichain)
  strategies/               PassiveFullRange, VolBand, MomentumSkew, MeanRevert, SignedRangeStrategy (EIP-712)
  periphery/                DarwinLens (typed views)
test/                       unit, integration, invariant, fork, gas, sim (replay + RESULTS.md)
script/                     DeployDarwin, DeployReceiver, DeployReactive, check-layout.sh
agents/                     flow bot (testnet trading flow) and the EIP-712 curator agent
frontend/                   Next.js app: landing, research, overview, leaderboard, curator pages, epochs, vault, curate
deployments/1301.json       every deployed address
```

## Build, test and run

**Prerequisites:** [Foundry](https://getfoundry.sh), Node.js 22 or later, and pnpm (`corepack enable` picks up the
pinned version). The commands are bash. On Windows, use Git Bash or WSL, and clone into a short path such as `C:\src`:
the Uniswap dependencies nest submodules four levels deep, and under a long folder path git hits the Windows
path-length limit. If a few deeply nested submodules still fail to clone, the build does not need them: they are the
dependencies' own test libraries.

**Contracts** (Foundry, solc 0.8.30, Cancun). The first build compiles the hook through via-IR and takes a while,
roughly 6 minutes on CI and longer on a laptop. Later builds are cached.

```bash
git clone --recursive https://github.com/Manuel-dev01/darwin && cd darwin
forge build --sizes
forge test                                        # unit, integration, invariants (~20 min, mostly invariants)
forge test --no-match-contract Invariant          # everything but the invariants, under 2 min
forge test --match-path "test/invariant/*"        # invariants only
forge test --match-path "test/fork/*" --fork-url https://sepolia.unichain.org
REPLAY=true FOUNDRY_PROFILE=sim forge test --match-path test/sim/Replay.t.sol -vv
forge coverage --ir-minimum --report summary --no-match-path "test/{fork,sim}/*" \
  --no-match-contract Invariant --no-match-test "gas|fullPoolEpochFitsCallbackGas"
```

Gas-budget tests are left out of the coverage run because instrumentation inflates gas; they run in the normal suite.

**Frontend** ([frontend/README.md](frontend/README.md)):

```bash
pnpm --dir frontend install
pnpm --dir frontend dev          # http://localhost:3000
pnpm --dir frontend test
```

**Agents** ([agents/README.md](agents/README.md)). The live deployment's flow bot and curator agent already run on a
hosted worker, so you don't need to start them. To watch one tick against the live pool without a key or a
transaction:

```bash
pnpm --dir agents install
pnpm --dir agents test
export DRY_RUN=1 ONCE=1 \
  TOKEN0=0x33B55Bb3d77107391c13A79d1E3BC3042fD9040d TOKEN1=0xe438F4aB38CE2EB9cf17E449e7D6812D63736397 \
  HOOK=0x9797C655b26F5Fe344F7119342bcABb6B89c38C0 ORACLE_ADAPTER=0x86453aC89b5ad066de37152Aa25A020693CE48eb \
  STRATEGY=0xfEec9f8c88AddC09262996ae64aeB3E4307d2708
pnpm --dir agents flow           # testnet trading flow: arbitrage to Chainlink plus noise
pnpm --dir agents curator        # the EIP-712 curator agent for SignedRangeStrategy
```

Each prints one JSON line with what it read and what it would send. Running them for real needs a funded testnet key
in `agents/.env` (see `agents/.env.example`).

**Deploy** to testnet with `script/DeployDarwin.s.sol`, then `DeployReceiver` and `DeployReactive`. Each script's header
lists the environment it reads.

## Security model and known limits

- **Withdrawals never depend on the oracle.** A stale or broken feed pauses deposits and settlement; exits stay open in
  every phase.
- **Curators cannot hurt depositors beyond the guardrails.** Strategies are called by `staticcall` with 100k gas. Every
  proposed range is checked for alignment, width, offset from the oracle and value conservation. A failing strategy
  earns a fault and is skipped, and three faults retire it.
- **Manipulation resistance.** Scores and deposits use the oracle price, and deposits and settlement also require spot
  and TWAP within 1% of it. Liquidity moves carry no swap legs to sandwich.
- **Rounding.** Exact claim-unit ledgers, a virtual share offset, and every rounding step toward the vault.

Known limits, also listed in [ARCHITECTURE.md](ARCHITECTURE.md):
- A depositor can withdraw just before a settlement to avoid that epoch's fee dilution.
- Inventory can drift toward one token in a trending market, because reallocation never swaps.
- The contracts are unaudited and deployed only to testnet.

## Documentation

| Document | What it covers |
|---|---|
| [ARCHITECTURE.md](ARCHITECTURE.md) | The system end to end: components, an epoch traced from swap to reallocation, accounting, probation, curator economics, the tape, safety rails, invariants, design decisions and a source map |
| [test/sim/RESULTS.md](test/sim/RESULTS.md) | The replay's method, data and every result, including the ones that don't flatter Darwin |
| [frontend/README.md](frontend/README.md) | The web app: routes, data sources, the browser sweep and the wallet E2E |
| [agents/README.md](agents/README.md) | The flow bot and the EIP-712 curator agent |

## Stack

Foundry (solc 0.8.30, Cancun, via-IR for the hook) · [uniswapfoundation/v4-template](https://github.com/uniswapfoundation/v4-template)
· OpenZeppelin [uniswap-hooks](https://github.com/OpenZeppelin/uniswap-hooks) (`BaseHook`, `CurrencySettler`) · Solady ·
Reactive Network `reactive-lib` · Chainlink `AggregatorV3Interface` · Next.js, viem, three.js.

Built for the UHI11 Hookathon (Atrium Academy × Uniswap Foundation). MIT licensed.
