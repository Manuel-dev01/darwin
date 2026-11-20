// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @title IDarwinAutomation
/// @notice The permissionless, self-gating entrypoints a keeper (the Reactive callback receiver) drives.
/// @dev Each call validates its own preconditions (time, phase, oracle freshness, rate limits) and reverts otherwise,
///      so a keeper can never force a premature or repeated action; it can only save everyone the gas of waiting.
interface IDarwinAutomation {
    /// @notice Settle the ended epoch: poke positions, score sleeves, update weights. Moves the pool to Reallocating.
    function settleEpoch(PoolKey calldata key) external;

    /// @notice Run up to `maxSleeves` reallocation steps; returns true when reallocation has finished.
    function reallocate(PoolKey calldata key, uint8 maxSleeves) external returns (bool done);

    /// @notice Re-place one live sleeve at its strategy's ranges (guarded, rate-limited).
    function rebalanceSleeve(PoolKey calldata key, uint8 sleeveId) external;
}
