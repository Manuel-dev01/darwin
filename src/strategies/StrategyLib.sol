// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IDarwinStrategy} from "../interfaces/IDarwinStrategy.sol";
import {IDarwinTape} from "../interfaces/IDarwinTape.sol";

/// @title StrategyLib
/// @notice Shared tick math and bounded tape reads for Darwin curator strategies.
/// @dev Every helper works in int256 so no intermediate can overflow int24, and none of them reverts for a tick inside
///      [TickMath.MIN_TICK, TickMath.MAX_TICK] and a tick spacing in [1, 32767]. When a desired range would leave the
///      usable tick range, the helpers degrade to the full usable range (base) or to "no limit" (limit), both of which
///      the hook's guardrails accept whenever any proposal could be accepted at all.
library StrategyLib {
    /// @notice Floors `tick` to a multiple of `tickSpacing`, rounding toward negative infinity.
    /// @dev Solidity's `/` truncates toward zero, so a negative tick that is not a multiple steps down one spacing.
    function floorTick(int256 tick, int256 tickSpacing) internal pure returns (int256 floored) {
        floored = (tick / tickSpacing) * tickSpacing;
        if (floored > tick) floored -= tickSpacing;
    }

    /// @notice Ceiling division for a non-negative numerator and a positive denominator.
    function ceilDiv(int256 a, int256 b) internal pure returns (int256) {
        return (a + b - 1) / b;
    }

    /// @notice Whether [lower, upper) is non-empty and inside the usable ticks for `tickSpacing`.
    function inBounds(int256 lower, int256 upper, int24 tickSpacing) internal pure returns (bool) {
        return
            lower < upper && lower >= TickMath.minUsableTick(tickSpacing)
                && upper <= TickMath.maxUsableTick(tickSpacing);
    }

    /// @notice The full usable range for `tickSpacing`, with no limit range.
    function fullRange(int24 tickSpacing) internal pure returns (IDarwinStrategy.RangeProposal memory r) {
        r.baseLower = TickMath.minUsableTick(tickSpacing);
        r.baseUpper = TickMath.maxUsableTick(tickSpacing);
    }

    /// @notice A base range of `2 * halfUnits` spacings around the floored oracle tick, shifted by `skewUnits`.
    /// @dev With a = floorTick(oracleTick): lower = a - (halfUnits - skewUnits) * ts, upper = a + (halfUnits +
    ///      skewUnits) * ts. The caller keeps |skewUnits| <= halfUnits - 1 and halfUnits >= 1, so lower <= a - ts <
    ///      oracleTick and upper >= a + ts > oracleTick: the base always contains the oracle tick and its centre
    ///      a + skewUnits * ts sits within |skewUnits| * ts of it. Falls back to the full range if out of bounds.
    function base(int24 oracleTick, int24 tickSpacing, int256 halfUnits, int256 skewUnits)
        internal
        pure
        returns (IDarwinStrategy.RangeProposal memory r)
    {
        int256 ts = tickSpacing;
        int256 a = floorTick(oracleTick, ts);
        int256 lower = a - (halfUnits - skewUnits) * ts;
        int256 upper = a + (halfUnits + skewUnits) * ts;
        if (!inBounds(lower, upper, tickSpacing)) return fullRange(tickSpacing);
        r.baseLower = int24(lower);
        r.baseUpper = int24(upper);
    }

    /// @notice Sets the limit range on `r` if it fits the usable ticks; otherwise leaves "no limit".
    function setLimit(IDarwinStrategy.RangeProposal memory r, int256 lower, int256 upper, int24 tickSpacing)
        internal
        pure
    {
        if (!inBounds(lower, upper, tickSpacing)) return;
        r.limitLower = int24(lower);
        r.limitUpper = int24(upper);
    }

    /// @notice `IDarwinTape.sigmaTicks` with a hard gas stipend and a fixed 32-byte return copy.
    /// @dev A reverting tape, a tape that burns its whole stipend, an EOA, a short return and a return bomb all yield
    ///      ok = false and cost at most `gasStipend` plus a few hundred gas. Nothing here can revert.
    function readSigma(IDarwinTape tape, bytes32 poolId, uint32 window, uint256 gasStipend)
        internal
        view
        returns (bool ok, uint256 sigma)
    {
        bytes4 sel = IDarwinTape.sigmaTicks.selector;
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(m, sel)
            mstore(add(m, 0x04), poolId)
            mstore(add(m, 0x24), window)
            ok := staticcall(gasStipend, tape, m, 0x44, 0x00, 0x20)
            ok := and(ok, gt(returndatasize(), 0x1f))
            sigma := mul(ok, mload(0x00))
        }
    }

    /// @notice `IDarwinTape.twapTick` with a hard gas stipend; a word that is not a valid int24 counts as a failure.
    function readTwap(IDarwinTape tape, bytes32 poolId, uint32 window, uint256 gasStipend)
        internal
        view
        returns (bool ok, int24 tick)
    {
        bytes4 sel = IDarwinTape.twapTick.selector;
        int256 word;
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(m, sel)
            mstore(add(m, 0x04), poolId)
            mstore(add(m, 0x24), window)
            ok := staticcall(gasStipend, tape, m, 0x44, 0x00, 0x20)
            ok := and(ok, gt(returndatasize(), 0x1f))
            word := mload(0x00)
            ok := and(ok, eq(signextend(2, word), word))
            word := mul(ok, word)
        }
        tick = int24(word);
    }
}
