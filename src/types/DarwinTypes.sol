// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IOracleAdapter} from "../interfaces/IOracleAdapter.sol";
import {IDarwinStrategy} from "../interfaces/IDarwinStrategy.sol";

/// @notice Lifecycle of a curator sleeve.
enum SleeveStatus {
    None,
    Probation,
    Live,
    Retired
}

/// @notice Epoch phase. Deposits and settlement require `Active`; withdrawals are always allowed.
enum Phase {
    Active,
    Reallocating
}

/// @notice Per-pool configuration, registered by the owner before the pool is initialized.
struct PoolConfig {
    IOracleAdapter oracle; // price source for mark-to-oracle valuation (token1 per token0, raw units)
    uint32 epochLength; // seconds
    uint16 maxOracleDevBps; // |pool price - oracle price| gate for deposits and settlement
    uint16 floorBps; // total exploration budget across sleeves
    uint64 etaWad; // Hedge learning rate
    uint32 rhoBps; // reward scale: r~ = clip(r / rho, -1, 1)
    uint16 capacityMultiple; // k: sleeve capital <= k * curator stake
    uint8 maxLive;
    uint8 maxProbation;
    uint16 probationEpochs; // epochs a probation sleeve is scored before it can be promoted (retired at 2x unpromoted)
    uint24 initialFee; // initial dynamic LP fee (pips), set in afterInitialize
    // guardrails (enforced by the hook, never trusted to strategies)
    int24 minWidth; // ticks
    int24 maxWidth; // ticks (full range is always allowed)
    int24 maxOffset; // max distance of a range's centre (base) or near edge (limit) from the oracle tick
    uint32 minRebalanceInterval; // seconds between rebalances of one sleeve
    uint16 maxValueLossBps; // value conservation: V_after >= V_before * (1 - eps)
}

/// @notice A hook-owned liquidity position. The PoolManager salt is `bytes32(uint256(sleeveId))`.
struct PositionRef {
    int24 tickLower;
    int24 tickUpper;
    uint128 liquidity;
}

/// @notice A curator-directed slice of the vault.
struct Sleeve {
    address curator;
    IDarwinStrategy strategy;
    SleeveStatus status;
    uint16 perfFeeBps;
    uint64 weightWad;
    uint128 stakeShares;
    uint128 idle0; // claim units attributed to this sleeve, not in a position
    uint128 idle1;
    uint128 hodl0; // epoch-start basket
    uint128 hodl1;
    uint128 startValue; // epoch-start value in token1 units at the oracle price
    uint128 hwm;
    int128 cumAlphaWad;
    uint32 epochsScored;
    uint8 strikes;
    uint8 nPos;
    uint64 lastRebalance;
    uint128 targetValue; // reallocation target (token1 units at the settle price), set by settleEpoch
    PositionRef[2] pos; // base + limit
}

/// @notice Mutable per-pool state.
struct PoolState {
    bool configured;
    bool initialized;
    Phase phase;
    uint8 sleeveCount;
    uint8 liveCount;
    uint8 probationCount;
    uint8 cursor; // reallocation batch cursor
    uint32 epochIndex;
    uint64 endsAt;
    uint64 nudgedAt; // last keeper nudge (EpochDue / ReallocationStep re-emit) for the current epoch; 0 = none
    uint160 settleSqrtPriceX96; // oracle price snapshot taken by settleEpoch, used for this epoch's targets
    uint128 buffer0; // unallocated claim units
    uint128 buffer1;
    uint256 totalShares;
}

/// @notice A probation sleeve's paper-trading record. The sleeve's `pos[0]` is a real dust position (the probe) that
///         keeps both range ticks initialized, so the PoolManager tracks fee growth there. Scoring applies that fee
///         growth to `virtualL` (0.5% of the in-range liquidity at placement), marked to oracle exactly like a live sleeve.
struct Probe {
    uint128 virtualL; // virtual liquidity over pos[0]'s range for the current epoch; 0 = not placed
    uint256 fg0Start; // feeGrowthInside at placement
    uint256 fg1Start;
    uint128 hodl0; // virtual epoch-start basket (composition at the oracle price)
    uint128 hodl1;
    uint128 startValue;
    int96 cumVirtualWad; // sum of clipped virtual rewards r~ over the scored epochs
    int96 cumPassiveWad; // sum of the passive expert's r~ over the same epochs
    uint16 epochs; // epochs scored on probation
}
