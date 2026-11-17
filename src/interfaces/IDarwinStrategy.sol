// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IDarwinStrategy
/// @notice A curator strategy proposes ranges; the hook enforces every guardrail and places the liquidity.
/// @dev Called by the hook through a gas-capped staticcall. Implementations must be view-only.
interface IDarwinStrategy {
    struct RangeProposal {
        int24 baseLower;
        int24 baseUpper;
        int24 limitLower; // ignored when limitLower == limitUpper
        int24 limitUpper;
    }

    /// @param poolId the Darwin pool
    /// @param oracleTick tick of the oracle price
    /// @param poolTick current pool tick
    /// @param tickSpacing pool tick spacing
    function proposeRanges(bytes32 poolId, int24 oracleTick, int24 poolTick, int24 tickSpacing)
        external
        view
        returns (RangeProposal memory);
}
