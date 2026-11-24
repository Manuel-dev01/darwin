# Darwin architecture

Darwin is a single Uniswap v4 hook that runs a tournament of liquidity curators inside one pool. This document
describes the contracts as built, how value moves between them, and the safety properties each part relies on.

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
