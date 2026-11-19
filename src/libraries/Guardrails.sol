// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IDarwinStrategy} from "../interfaces/IDarwinStrategy.sol";

/// @title Guardrails
/// @notice Range and value checks the hook enforces on every strategy proposal. Strategies are never trusted.
/// @dev Rules:
///      - every range: lower < upper, both aligned to tickSpacing, both inside the usable tick range,
///        width within [minWidth, maxWidth] (full range is always allowed)
///      - base: contains the oracle tick, and its centre is within maxOffset of it (full range exempt)
///      - limit (optional): entirely on one side of the oracle tick, near edge within maxOffset of it
///      - value: V_after >= V_before * (1 - maxValueLossBps), measured at the oracle price
library Guardrails {
    error Misaligned();
    error EmptyRange();
    error OutOfBounds();
    error WidthOutOfBounds();
    error BaseMustContainOracle();
    error OffsetTooLarge();
    error LimitMustBeOneSided();
    error ValueNotConserved(uint256 before, uint256 afterValue);

    struct Params {
        int24 tickSpacing;
        int24 minWidth;
        int24 maxWidth;
        int24 maxOffset;
    }

    function isFullRange(int24 lower, int24 upper, int24 tickSpacing) internal pure returns (bool) {
        return lower == TickMath.minUsableTick(tickSpacing) && upper == TickMath.maxUsableTick(tickSpacing);
    }

    function checkRange(int24 lower, int24 upper, Params memory p) internal pure {
        if (lower >= upper) revert EmptyRange();
        if (lower % p.tickSpacing != 0 || upper % p.tickSpacing != 0) revert Misaligned();
        if (lower < TickMath.minUsableTick(p.tickSpacing) || upper > TickMath.maxUsableTick(p.tickSpacing)) {
            revert OutOfBounds();
        }
        if (isFullRange(lower, upper, p.tickSpacing)) return;
        int24 width = upper - lower;
        if (width < p.minWidth || width > p.maxWidth) revert WidthOutOfBounds();
    }

    /// @return hasLimit whether the proposal includes a limit range
    function checkProposal(IDarwinStrategy.RangeProposal memory r, int24 oracleTick, Params memory p)
        internal
        pure
        returns (bool hasLimit)
    {
        checkRange(r.baseLower, r.baseUpper, p);
        if (oracleTick < r.baseLower || oracleTick >= r.baseUpper) revert BaseMustContainOracle();
        if (!isFullRange(r.baseLower, r.baseUpper, p.tickSpacing)) {
            int256 mid = (int256(r.baseLower) + int256(r.baseUpper)) / 2;
            if (_abs(mid - oracleTick) > uint256(int256(p.maxOffset))) revert OffsetTooLarge();
        }

        hasLimit = r.limitLower != r.limitUpper;
        if (!hasLimit) return false;
        checkRange(r.limitLower, r.limitUpper, p);
        uint256 gap;
        if (r.limitLower > oracleTick) gap = uint256(int256(r.limitLower) - oracleTick);
        else if (r.limitUpper <= oracleTick) gap = uint256(int256(oracleTick) - r.limitUpper);
        else revert LimitMustBeOneSided();
        if (gap > uint256(int256(p.maxOffset))) revert OffsetTooLarge();
    }

    function checkValueConserved(uint256 before, uint256 afterValue, uint16 maxLossBps) internal pure {
        if (afterValue * 10_000 < before * (10_000 - uint256(maxLossBps))) {
            revert ValueNotConserved(before, afterValue);
        }
    }

    function _abs(int256 x) private pure returns (uint256) {
        return uint256(x < 0 ? -x : x);
    }
}
