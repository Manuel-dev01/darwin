// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @title IDarwinEvents
/// @notice Events the hook emits for automation. The Reactive contract derives its subscription topics from these
///         selectors (e.g. `IDarwinEvents.EpochDue.selector`), so hook and RSC can never drift apart.
interface IDarwinEvents {
    /// @notice The current epoch has ended and can be settled. Emitted from afterSwap once the epoch is due, and
    ///         re-emitted at most every 15 minutes while it stays unsettled (so a failed callback is retried).
    event EpochDue(PoolId indexed poolId, uint32 indexed epochIndex);

    /// @notice One reallocation batch ran. `done` is true when the epoch's reallocation has finished. afterSwap
    ///         also re-emits the current cursor (`done == false`) if reallocation stalls, as a keeper nudge.
    event ReallocationStep(PoolId indexed poolId, uint32 indexed epochIndex, uint8 cursor, bool done);

    /// @notice A swap moved the pool tick across a live sleeve's range boundary.
    event SleeveOutOfRange(PoolId indexed poolId, uint8 indexed sleeveId, int24 tick);

    /// @notice A probation sleeve's virtual epoch was scored. `rWad` is its raw virtual excess return; the running
    ///         sums are the clipped rewards of the sleeve and of the passive expert over the same epochs.
    event ProbationScored(
        PoolId indexed poolId,
        uint8 indexed sleeveId,
        uint32 indexed epochIndex,
        int256 rWad,
        int256 cumVirtualWad,
        int256 cumPassiveWad,
        uint16 epochs
    );

    /// @notice A probation sleeve passed and joins the live set at the floor weight this epoch.
    event SleevePromoted(PoolId indexed poolId, uint8 indexed sleeveId, uint32 indexed epochIndex);

    /// @notice A sleeve left the tournament. Reason 1: three strikes. Reason 2: probation expired unpromoted.
    ///         Its capital returns to the buffer at this epoch's reallocation; its stake stays locked.
    event SleeveRetired(PoolId indexed poolId, uint8 indexed sleeveId, uint32 indexed epochIndex, uint8 reason);
}
