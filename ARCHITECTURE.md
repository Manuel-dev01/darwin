# Darwin architecture

Darwin is a single Uniswap v4 hook that runs a tournament of liquidity curators inside one pool. This document
describes the contracts as built, how value moves between them, and the safety properties each part relies on.

## Contents

1. [The picture](#the-picture)
2. [Contracts](#contracts)
3. [Hook callbacks](#hook-callbacks)
4. [An epoch, end to end](#an-epoch-end-to-end)
5. [Deposit and withdraw](#deposit-and-withdraw)
6. [Accounting model](#accounting-model)
7. [Epoch lifecycle](#epoch-lifecycle)
8. [Probation (paper trading)](#probation-paper-trading)
9. [Curator economics](#curator-economics)
10. [The tape](#the-tape)
11. [Off-chain components](#off-chain-components)
12. [Safety rails](#safety-rails)
13. [Invariants](#invariants)
14. [Size budget](#size-budget)
15. [Design decisions](#design-decisions)
16. [Source map](#source-map)

## The picture

```mermaid
flowchart LR
    subgraph Users
        LP[Depositors]
        CUR[Curators<br/>strategy contracts, EOAs, AI agents]
        TR[Traders]
    end

    subgraph Unichain["Unichain Sepolia"]
        PM[(PoolManager<br/>ERC-6909 claims)]
        subgraph HOOK["DarwinHook (one address, flags 0x38C0)"]
            V[VaultModule<br/>shares, deposit, in-kind withdraw]
            S[SleeveModule<br/>guarded rebalance]
            E[EpochModule<br/>settle, reallocate]
            T[Tape<br/>TWAP, sigma, sentinel]
        end
        X[DarwinExtension<br/>config, registration, views]
        OR[ChainlinkOracleAdapter]
        ST[Strategies<br/>Passive, VolBand, Momentum,<br/>MeanRevert, Signed EIP-712]
        RX[DarwinCallbackReceiver]
        LENS[DarwinLens]
    end

    subgraph Lasna["Reactive Lasna"]
        RSC[DarwinReactive RSC]
    end
    CL[(Chainlink ETH/USD<br/>Ethereum Sepolia)]

    LP -- ERC-20 in / out --> V
    TR -- swaps --> PM
    PM -- beforeSwap / afterSwap --> T
    V & S & E -- one unlock, claims net-settle --> PM
    S -- 100k-gas staticcall --> ST
    ST -. reads tape .-> T
    CUR -- deploy / sign --> ST
    V & E -- price --> OR
    T -- EpochDue, SleeveOutOfRange --> RSC
    CL -- AnswerUpdated --> RSC
    RSC -- callbacks --> RX
    RX -- settle / reallocate / rebalance --> E & S
    HOOK -- fallback DELEGATECALL --> X
    LENS -. typed views .-> HOOK
```

## Contracts

| Contract | Role |
|---|---|
| `DarwinHook` | The hook. Owns every position in its pool and every claim balance. Composes the modules below and forwards every other selector to `DarwinExtension`. |
| `DarwinExtension` | The cold path: `configurePool`, sleeve registration and every read-only view (`navAt`, `sleeveValueAt`, `previewRanges`, `lensData`, `sleeveCount`, `sleeveStatus`). Runs only inside the hook, by `DELEGATECALL` from its `fallback`. |
| `modules/DarwinState` | Every storage variable, error and event. The hook and the extension both inherit exactly this, so they share one layout. |
| `modules/VaultModule` | ERC-6909 vault shares (`id = uint256(poolId)`). Oracle-valued deposits priced on payout NAV; pro-rata, in-kind withdrawals that never read the oracle. |
| `modules/SleeveModule` | Permissionless, rate-limited, guard-railed rebalances. |
| `modules/EpochModule` | `settleEpoch` (score, charge fees, allocate) and `reallocate` (batched, cursor-driven capital moves). |
| `libraries/Tape` | Per-block ring buffer of `(tickCumulative, varianceCumulative)` plus a one-slot boundary sentinel. |
| `libraries/*Logic` | Linked libraries that run by `DELEGATECALL` in the hook's context, keeping the hook under the EIP-170 limit: `SleeveLogic`, `VaultLogic`, `EpochLogic`, `ProbationLogic`, `FeeLogic`, `TapeLogic`, and `HedgeAllocator`. |
| `periphery/DarwinLens` | Typed struct getters (pool state, config, sleeves) for front ends and scripts. |
| `oracle/ChainlinkOracleAdapter` | Two-feed Chainlink adapter: per-feed staleness, decimals read at deploy, L2 sequencer check. It reverts `StaleOracle` instead of returning a bad price. |
| `strategies/*` | Five curator strategies. Each is a pure proposal function `proposeRanges(poolId, oracleTick, poolTick, tickSpacing)`. |
| `reactive/DarwinReactive` | Reactive Smart Contract on Lasna. It subscribes to the hook's automation events and to Chainlink `AnswerUpdated`. |
| `reactive/DarwinCallbackReceiver` | Destination contract on Unichain. It wraps every hook call in `try/catch`, because the hook gates itself. |

## Hook callbacks

| Callback | What it does |
|---|---|
| `beforeInitialize` | Requires a dynamic-fee pool and a configuration registered by the owner. |
| `afterInitialize` | Seeds the tape, opens epoch 0, and sets the initial dynamic LP fee. |
| `beforeAddLiquidity` | Always reverts. The hook's own adds skip it (`noSelfCall`), so the pool is hook-exclusive and every position belongs to a sleeve. |
| `beforeSwap` | Writes at most one tape observation per block: the pre-swap tick. No delta, no fee override. |
| `afterSwap` | (1) If the epoch is overdue, emits `EpochDue` (or re-emits the reallocation cursor), rate-limited to one nudge per 15 minutes. (2) Reads the sentinel slot. Only when the tick has left the bracket of live range boundaries does it emit `SleeveOutOfRange` for the sleeves that left range, then recompute the bracket. |

## An epoch, end to end

This is epoch 2 of the live deployment, step by step, with its real transactions on Unichain Sepolia. Every settled epoch
looks the same; the README lists them all.

```mermaid
sequenceDiagram
    autonumber
    participant T as Trader (flow bot)
    participant PM as PoolManager
    participant H as DarwinHook
    participant R as DarwinReactive (Lasna)
    participant X as DarwinCallbackReceiver
    T->>PM: swap
    PM->>H: beforeSwap (write the tape)
    PM->>H: afterSwap
    H-->>R: EpochDue(poolId, 2), because the epoch is over
    R->>R: react(): throttles, choose the callback
    R-->>X: Callback onEpochDue (via Reactive's callback proxy)
    X->>H: try settleEpoch(key)
    H->>H: gate: fresh oracle, spot and TWAP within 1%
    H->>H: score every sleeve at the oracle, Hedge update, fees, probation
    X->>H: try reallocate(key, batch)
    H->>PM: unlock: release over-target sleeves into the buffer (claims)
    H-->>R: ReallocationStep(cursor, done = false)
    R-->>X: Callback onReallocate
    X->>H: try reallocate(key, batch)
    H->>PM: unlock: fund under-target sleeves, place their ranges (claims)
    H-->>R: ReallocationStep(done = true): epoch 3 starts
```

| Step | Transaction |
|---|---|
| 1–4. The swap that emitted `EpochDue` (block 69189029) | [`0x28ba0ebd…0f5d`](https://sepolia.uniscan.xyz/tx/0x28ba0ebdcf2f62986441c29b84c141efd1eb9f2186874d19410aee297fe30f5d) |
| 6–11. Settle and the first reallocation batch, 2 blocks later | [`0xa865250c…10b9`](https://sepolia.uniscan.xyz/tx/0xa865250cd3b41cc327b0f383d71aad05c799291ef15d40ffb7198ab96bfa10b9) |
| 12–14. Reallocation | [`0x0d655e16…07ce`](https://sepolia.uniscan.xyz/tx/0x0d655e1671421ce8317d5664b7ef9180b358c8d927f56a0596543292ac4b07ce) |
| 15–16. Last batch; epoch 3 begins | [`0xd514fda8…64ec`](https://sepolia.uniscan.xyz/tx/0xd514fda82c7eb0c26b724d96527f4bf4839b80d072d54285936bec4c837b64ec) |

None of the three callbacks contains an ERC-20 `Transfer` of either pool token. Every capital move between curators is a
change to the hook's ERC-6909 claim ledger, and each currency is net-settled once per `unlock`.

If a callback reverts inside the receiver (for example, the price gate is closed because the pool has drifted from
Chainlink), nothing is lost. The epoch stays due, and the next swap at least 15 minutes after the last nudge emits
`EpochDue` again. Every entrypoint is permissionless and gates itself, so anyone can also call `settleEpoch` and
`reallocate` directly.

## Deposit and withdraw

```mermaid
sequenceDiagram
    participant U as User
    participant H as DarwinHook
    participant O as Oracle adapter
    participant PM as PoolManager
    Note over U,PM: Deposit (oracle-gated)
    U->>H: deposit(key, amount0, amount1, minShares, to)
    H->>O: sqrtPriceX96 (reverts StaleOracle if stale)
    H->>H: gate: spot and 5-min TWAP within maxOracleDevBps
    H->>PM: unlock: take ERC-20s, mint claims into the buffer
    H->>U: mint ERC-6909 shares, priced on payout NAV, rounded for the vault
    Note over U,PM: Withdraw (never reads the oracle)
    U->>H: withdraw(key, shares, min0, min1, to)
    H->>H: burn shares first
    H->>PM: unlock: pro-rata slice of the buffer, every sleeve's idle claims and liquidity
    PM->>U: ERC-20s in kind
```

Deposits accept any mix of the two tokens; both are valued at the oracle. New capital sits in the buffer until the next
reallocation hands it to the sleeves. A withdrawal is always in kind and always open: it is the one path that must keep
working when everything else is paused.

## Accounting model

- **Exact claim units.** Every token the vault holds is an ERC-6909 claim on the PoolManager. Each is attributed to
  exactly one place: the pool buffer, a sleeve's idle balance, or a sleeve's positions.
- **Claims-only.** ERC-20 transfers happen only on `deposit` and `withdraw`. Settlement, reallocation and rebalancing
  run inside a single `unlock`, and each currency is net-settled once, with one claim mint or burn.
- **Salted positions.** A sleeve's positions use `salt = sleeveId`. The PoolManager therefore attributes fees to each
  curator exactly, even when two sleeves hold the same range.
- **Shares.** A deposit is valued at the oracle. It is priced against the *payout NAV*: what the vault would hand out
  on withdrawal right now (positions at the pool-price composition), also valued at the oracle. LP value is concave
  in price, so this is never below mark-to-oracle NAV. Pricing against mark-to-oracle NAV instead would let a
  same-block deposit and withdrawal pocket the gap whenever pool and oracle differ inside the gate. A virtual offset
  (1e6 shares : 1 wei) guards against donation and inflation attacks. Every rounding step favours the vault.
- **Exits.** A withdrawal burns shares first, then takes the pro-rata slice of the buffer and of every sleeve (idle
  balances and liquidity) in kind. It never reads the oracle, so a stale or broken feed cannot trap funds.

## Epoch lifecycle

```mermaid
stateDiagram-v2
    [*] --> Active: afterInitialize (epoch 0, genesis)
    Active --> Reallocating: settleEpoch<br/>(epoch over, fresh oracle, spot + TWAP gate)
    Reallocating --> Reallocating: reallocate(maxSteps)<br/>cursor < 2n
    Reallocating --> Active: last step<br/>snapshot HODL baskets, epoch += 1
```

1. **Settle.** Scores each live sleeve (uncollected fees included, without touching a position):
   `r = (V1 − H1) / V0`, where `V1` is the sleeve's value at the oracle price now, `H1` is its epoch-start basket at
   the same price, and `V0` is its epoch-start value. Pool-price manipulation therefore cannot move a score.
2. **Allocate.** A Hedge (multiplicative-weights) update over clipped returns, with an exploration floor and capacity
   caps (a staked sleeve may hold at most `k ×` the value of its stake).
3. **Reallocate.** `2n` steps. Steps `[0, n)` release value from over-target sleeves into the buffer. Steps `[n, 2n)`
   fund under-target sleeves and re-place them at their strategy's guard-railed ranges. Capital moves are ledger
   entries; only liquidity adds and removes touch the PoolManager.

A strategy that reverts, runs out of its 100k gas budget, or proposes an out-of-bounds range is skipped and earns a
strike. It can never block settlement. Three strikes retire a sleeve; the passive expert (the lowest-id live sleeve)
is never retired.

## Probation (paper trading)

A new curator calls `registerSleeve` with a strategy and a stake of vault shares. The sleeve enters **Probation**:
it gets no LP capital, only a probe.

- **Probe.** At each reallocation the sleeve holds a real position of `1e4` liquidity (dust, a few wei, funded from
  the buffer in claims) at its strategy's base range. The probe stays in place while the range is unchanged. The dust
  keeps both range ticks initialized, so the PoolManager tracks `feeGrowthInside` there exactly.
- **Virtual position.** When reallocation finishes, at the same moment live sleeves snapshot their epoch-start
  baskets, the probe opens a virtual position of `virtualL` = 0.5% of the active liquidity over the same range. It
  records the fee growth inside and a virtual basket at the oracle price.
- **Virtual score.** At settlement the probe earns `virtualL × Δ feeGrowthInside` in virtual fees, and the virtual
  principal is marked to the oracle. Its return is `r = (V1 − H1) / V0`, exactly the formula live sleeves use.
- **Accuracy.** A virtual position doesn't dilute the fee growth it earns, so it overestimates an equal real position
  by about `virtualL / L_inRange`. Sizing against in-range liquidity rather than NAV bounds this error at about 0.5%
  whatever the range width. `test_probeAccuracyVsEqualRealPosition` measures 0.50% against a counterfactual real
  position.
- **Promotion.** At each settlement, after `probationEpochs` scored epochs, a probation sleeve with no strikes is
  promoted when its clipped rewards beat the passive expert's over the same epochs, after a 20% haircut applied
  toward minus infinity. It joins that epoch's Hedge update at the floor weight and receives real capital in the
  same reallocation.
- **Retirement.** A probation sleeve that isn't promoted by `2 × probationEpochs`, or that collects three strikes, is
  retired. Up to `maxProbation` sleeves run at once. A retired sleeve is drained at the same epoch's reallocation and
  its slot is reused, and registration needs a stake of at least `minStakeBps` of the share supply, so the registry
  can't be filled up. Curators can enter only after the genesis passive sleeve exists, so nobody can take its place.

## Curator economics

- **Performance fee.** `bps × max(0, V1 − max(H1, HWM))`, charged at settlement: only on value above both the sleeve's
  HODL basket and its high-water mark. Capital moves in and out at every reallocation, so the mark is kept per unit of
  capital (`unitWad` compounds `V1 / V0`) and flows never move it.
- **Escrow and vesting.** The fee is minted as vault shares into escrow, priced on payout NAV and rounded for the vault.
  Each epoch vests `1 / vestLeft` of the unvested balance. One fee vests linearly over 24 epochs; a later fee blends its
  remaining time in, weighted by shares.
- **Clawback.** An epoch below HODL burns `bps × (H1 − V1)` worth of unvested escrow, before that epoch's vesting step.
  Vested shares are never touched.
- **Stake and exit.** Stake is locked in the hook. `requestCuratorExit` retires the sleeve at the next settlement:
  capital returns to the vault, unvested fees are burned, and stake plus vested fees become claimable after 7 days.
- **Fee vote.** Each live curator may vote for the pool's LP fee within `[minFee, maxFee]`. At settlement the fee moves
  to the weight-weighted median (`updateDynamicLPFee`). A curator who hasn't voted counts as voting for the current
  fee, so a minority can't move it.
- **Flows aren't performance.** A withdrawal takes the same slice of a sleeve and of its epoch-start basket, so it
  never changes a score, a fee or a clawback.

Known limits: a depositor can withdraw just before settlement to avoid that epoch's fee dilution, or deposit just
before one to share in a clawback. A genesis sleeve's stake is paid by the owner but is returned to the sleeve's curator.

## The tape

- **Observation.** `beforeSwap` writes the tick that held since the previous write:
  `tickCumulative += tick · Δt` and `varCumulative += (tick − lastTick)²`. Same-block swaps cost one SLOAD.
  The ring holds 1024 observations.
- **Views.** `twapTick(poolId, window)` and `sigmaTicks(poolId, window)` implement `IDarwinTape`. They carry no
  reentrancy lock, because strategies read them from inside the hook's own guarded strategy call.
- **Gate.** Deposits and settlement require both the spot price and the 5-minute TWAP to be within
  `maxOracleDevBps` of the oracle. The spot check stops a one-block push. The TWAP check catches an oracle that is
  fresh but lagging the market. Rebalances and reallocation use the spot check only, so they can follow an oracle
  move at once.
- **Sentinel.** One slot holds `[lower, upper)`: the nearest live range boundaries around the current tick. Swaps that
  stay inside pay one SLOAD. Crossing it triggers the cold path, which announces the sleeves whose base range the
  tick just left. Each exit is announced once, and a move back into range is not announced.

## Off-chain components

| Component | Where | Role |
|---|---|---|
| Reactive Smart Contract | `src/reactive/DarwinReactive.sol` on Reactive Lasna | Subscribes to the hook's `EpochDue`, `ReallocationStep` and `SleeveOutOfRange` events and to Chainlink `AnswerUpdated` on Ethereum Sepolia. It turns each event into a callback with its own gas limit and throttle. It holds no authority: every hook entrypoint it reaches is permissionless and gates itself. |
| Callback receiver | `src/reactive/DarwinCallbackReceiver.sol` on Unichain Sepolia | Accepts callbacks only from Reactive's callback proxy and this RSC's id, and wraps each hook call in `try/catch` so a gated or failing call never bricks the subscription. |
| Curator agent | `agents/src/curator-bot.ts` | An off-chain curator for `SignedRangeStrategy`. Every 5 minutes it samples the oracle tick and sizes a base range from realised volatility, optionally with a momentum-skewed limit range. When the ranges change meaningfully it signs an EIP-712 `RangeUpdate` and relays it to the strategy's `submit`. The strategy verifies the signature, the nonce and the expiry, and falls back to a fixed band when no fresh update exists. |
| Flow bot | `agents/src/flow-bot.ts` | Testnet-only trading flow. It arbitrages the pool back to Chainlink, then adds a little random noise volume, because testnet pools have no organic traders. |
| Web app | `frontend/` (https://darwin-hook.vercel.app) | Reads live state from `DarwinLens`, the oracle adapter, StateView and the hook over the public RPC. Event history comes from a server route backed by the Etherscan v2 logs API, because the public RPC caps `eth_getLogs` at 1,000 blocks. For each settlement it reads the receipts and checks that the transaction came through Reactive's callback proxy and moved no ERC-20. |

## Safety rails

| Threat | Rail |
|---|---|
| A curator's strategy is malicious or broken | Called by `staticcall` with 100k gas and a 128-byte return copy. Every output is checked by the hook's guardrails: alignment, width bounds, base containing the oracle tick within `maxOffset`, a one-sided limit, and value conservation within ε at the oracle price. |
| Pool-price manipulation | Mark-to-oracle valuation, plus the spot and TWAP gates on deposits and settlement. Rebalances are spot-gated, and liquidity changes include no swap legs to sandwich. |
| Oracle failure | Deposits, settlement and rebalances revert on a stale price. Withdrawals never read the oracle. |
| Rounding extraction | Virtual-offset shares, floor rounding toward the vault, and repeated tiny-withdrawal fuzzing. |
| A keeper callback fails | Every entrypoint is permissionless and gates itself. `afterSwap` re-nudges overdue work every 15 minutes. |
| Reentrancy | A transient-storage reentrancy guard on every permissionless state-changing entrypoint. PoolManager callbacks are `onlyPoolManager`. |

## Invariants

`test/invariant/` drives random sequences of deposits, pro-rata and dust withdrawals, round trips, swaps near and far
from the oracle, oracle moves, time, strategy changes, rebalances, outside-LP attempts and keeper-driven epochs. It
checks after every call:

| | Property |
|---|---|
| INV-1 | Claim solvency: the hook's ERC-6909 balance covers buffer + every idle ledger |
| INV-2 | Position mirror: every recorded position equals the PoolManager's, at the sleeve's salt |
| INV-3 | Share conservation; a reallocation never loses NAV beyond per-position rounding |
| INV-4 | Weights: normalised over live sleeves, passive expert > 0, floors and capacity caps hold at settlement |
| INV-5 | No free lunch: a same-block deposit + withdraw returns no more value than it put in |
| INV-6 | Withdraw fairness: no token paid above its pro-rata slice (beyond 1 wei per position) |
| INV-7 | Rebalances lose at most `maxValueLossBps` at the oracle price |
| INV-8 | Exclusivity: active liquidity is exactly the hook's in-range positions; outside adds revert |
| INV-9 | Epochs move forward, settle once each, and an Active pool has no reallocation in flight |
| INV-10 | Probation sleeves hold only dust: zero weight, zero target, at most one probe |
| INV-11 | Registry: counters match statuses, caps hold, the passive expert stays live |
| INV-12 | Share custody: the hook holds exactly the stakes, fee escrows and exit claims it owes |
| INV-13 | A withdrawal never moves a live sleeve's return |

`TinyWithdraw.t.sol` is the Bunni-class case: 10,000 dust withdrawals and deposits against live positions with
accrued fees. It checks that value per share never falls, the attacker never profits, the honest LP is made whole,
and claims match the ledger exactly.

## Size budget

The hook is split in two to stay under EIP-170 (24,576 bytes) as features land:

- **`DarwinHook`** keeps the hot path: hook callbacks, `deposit`, `withdraw`, `rebalanceSleeve`, `settleEpoch`,
  `reallocate`, and the tape views that strategies read inside their gas-capped staticcall. It is compiled with
  via-IR and pushes heavy logic into linked `*Logic` libraries.
- **`DarwinExtension`** holds everything else. The hook's `fallback` forwards any selector it doesn't implement by
  `DELEGATECALL` to an immutable extension address, so the extension runs against the hook's storage, owner and
  reentrancy lock, and `address(this)` is the hook. Called directly, the extension only sees its own empty storage.
  Front ends use the merged ABI of both contracts at the hook address.
- **One layout.** Both inherit `DarwinState` and nothing else declares storage. `script/check-layout.sh` compares
  the two compiled storage layouts in CI, struct members included.

Check the budget with `forge build --sizes`.

## Design decisions

| Decision | Why | Trade-off |
|---|---|---|
| **One pool, many sleeves** | Curators must be compared on the same swaps and the same price path, or scores mean nothing. One pool also concentrates liquidity instead of splitting it across vaults. | The hook carries a registry and a scheduler, so the size budget needs the extension split. |
| **Score against the sleeve's own HODL basket, marked to the oracle** | Removes the market's direction from the score, so a curator is rewarded for range management, not for being long ETH in a rally. Oracle marking makes pool-price manipulation useless. | A sleeve can lose money and still gain weight if holding lost more. The score measures skill, not P&L. |
| **Hedge (multiplicative weights) allocation** | A no-regret algorithm with known guarantees, cheap to run on-chain, and robust to a curator that is good for a while and then degrades. | It needs tuning (eta, reward scale, floor). The replay shows the frozen settings take capital from a loser but do not beat an equal split for depositors. |
| **Probation on a dust probe plus a virtual position** | A newcomer earns a record with zero depositor capital at risk. The probe keeps its range ticks initialised, so the PoolManager's own fee growth scores the virtual position. | The virtual position overestimates a real one by about 0.5% (measured), and a 20% haircut absorbs that. |
| **Claims-only reallocation** | Moving capital between curators is accounting, not trading. Doing it in ERC-6909 claims, net-settled once per currency per `unlock`, avoids ERC-20 transfers entirely and fits a full pool's epoch in one 3M-gas callback. | Reallocation never swaps, so in a trending market the vault's inventory can drift toward one token. |
| **Reactive for automation** | Epochs need a trigger nobody has to run or trust. A Reactive Smart Contract reacting to the hook's own events gives that, and it can also react to Chainlink moves and range exits. | Callbacks cost lREACT, and they rely on swaps to emit `EpochDue`. On a quiet pool the epoch waits for the next swap. |
| **Oracle-free withdrawals** | Exits must never depend on an external system. A stale or broken feed pauses deposits and settlement, never withdrawals. | Withdrawals pay in kind, not in a single token. |
| **Strategies as pure proposal functions under guardrails** | Anyone can write a curator, as a contract or as an off-chain signer, without being able to hurt depositors. The hook checks every proposal and places the liquidity itself. | Strategies cannot run arbitrary logic such as swaps or external calls during placement. |
| **Hook plus extension by `DELEGATECALL`** | Keeps the hot path (callbacks, deposit, withdraw, settle, reallocate) in one contract under EIP-170, and moves the cold path out without a proxy or a second address for users. | Both contracts must share one storage layout; `script/check-layout.sh` enforces it in CI. |

## Source map

| Concept | Code |
|---|---|
| Hook permissions and callbacks | [`DarwinHook.sol:63`](src/DarwinHook.sol#L63) `getHookPermissions`, [`:106`](src/DarwinHook.sol#L106) `_beforeAddLiquidity`, [`:117`](src/DarwinHook.sol#L117) `_beforeSwap`, [`:131`](src/DarwinHook.sol#L131) `_afterSwap` |
| Unlock dispatcher (every claims movement) | [`DarwinHook.sol:169`](src/DarwinHook.sol#L169) `unlockCallback` |
| Cold path forwarding | [`DarwinHook.sol:48`](src/DarwinHook.sol#L48) `fallback` → `DarwinExtension` |
| Deposit / withdraw | [`VaultModule.sol:42`](src/modules/VaultModule.sol#L42) `deposit`, [`:87`](src/modules/VaultModule.sol#L87) `withdraw`; [`VaultLogic.sol:26`](src/libraries/VaultLogic.sol#L26) `withdrawFromSleeves` |
| Share math (virtual offset, rounding) | [`ShareMath.sol:15`](src/libraries/ShareMath.sol#L15) `sharesForValue`, [`:26`](src/libraries/ShareMath.sol#L26) `valueForShares` |
| Settlement | [`EpochModule.sol:39`](src/modules/EpochModule.sol#L39) `settleEpoch`; [`EpochLogic.sol:73`](src/libraries/EpochLogic.sol#L73) `scoreAndWeigh` |
| Allocator | [`HedgeAllocator.sol:77`](src/libraries/HedgeAllocator.sol#L77) `update` |
| Reallocation | [`EpochModule.sol:71`](src/modules/EpochModule.sol#L71) `reallocate` |
| Mark to oracle | [`MarkToOracle.sol:70`](src/libraries/MarkToOracle.sol#L70) `sleeveAt` |
| Price gate | [`TapeLogic.sol:33`](src/libraries/TapeLogic.sol#L33) `gate` |
| Tape (TWAP, volatility, sentinel) | [`Tape.sol:77`](src/libraries/Tape.sol#L77) `write`, [`:172`](src/libraries/Tape.sol#L172) `twapTick`, [`:191`](src/libraries/Tape.sol#L191) `sigmaTicks`, [`:228`](src/libraries/Tape.sol#L228) `crossed` |
| Guardrails on strategy proposals | [`Guardrails.sol:36`](src/libraries/Guardrails.sol#L36) `checkRange`, [`:48`](src/libraries/Guardrails.sol#L48) `checkProposal`, [`:70`](src/libraries/Guardrails.sol#L70) `checkValueConserved` |
| Rebalance | [`SleeveModule.sol:44`](src/modules/SleeveModule.sol#L44) `rebalanceSleeve` |
| Probation | [`ProbationLogic.sol:255`](src/libraries/ProbationLogic.sol#L255) `open`, [`:165`](src/libraries/ProbationLogic.sol#L165) `virtualReturn`, [`:120`](src/libraries/ProbationLogic.sol#L120) `passes` |
| Performance fee, vesting, clawback | [`FeeLogic.sol:35`](src/libraries/FeeLogic.sol#L35) `settle` |
| Curator console | [`DarwinExtension.sol:77`](src/DarwinExtension.sol#L77) `registerSleeve`, [`:163`](src/DarwinExtension.sol#L163) `voteFee`, [`:174`](src/DarwinExtension.sol#L174) `requestCuratorExit`, [`:183`](src/DarwinExtension.sol#L183) `claimCuratorFees`, [`:192`](src/DarwinExtension.sol#L192) `claimExit` |
| Fee vote applied | [`EpochModule.sol:59`](src/modules/EpochModule.sol#L59) `updateDynamicLPFee` |
| Oracle adapter | [`ChainlinkOracleAdapter.sol:104`](src/oracle/ChainlinkOracleAdapter.sol#L104) `sqrtPriceX96`, [`:111`](src/oracle/ChainlinkOracleAdapter.sol#L111) `isFresh`, [`:134`](src/oracle/ChainlinkOracleAdapter.sol#L134) `_sqrtPrice` |
| Reactive RSC | [`DarwinReactive.sol:176`](src/reactive/DarwinReactive.sol#L176) subscriptions, [`:190`](src/reactive/DarwinReactive.sol#L190) `react`, [`:269`](src/reactive/DarwinReactive.sol#L269) `_request` |
| Callback receiver | [`DarwinCallbackReceiver.sol:113`](src/reactive/DarwinCallbackReceiver.sol#L113) `onEpochDue`, [`:127`](src/reactive/DarwinCallbackReceiver.sol#L127) `onReallocate`, [`:132`](src/reactive/DarwinCallbackReceiver.sol#L132) `onOutOfRange`, [`:142`](src/reactive/DarwinCallbackReceiver.sol#L142) `onOracleMove` |
| EIP-712 signed ranges | [`SignedRangeStrategy.sol:119`](src/strategies/SignedRangeStrategy.sol#L119) `submit`; signer in `agents/src/lib/eip712.ts` |
| Storage, events, errors | `src/modules/DarwinState.sol` (the only place storage is declared) |
