// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IDarwinStrategy} from "../interfaces/IDarwinStrategy.sol";
import {StrategyLib} from "./StrategyLib.sol";

/// @title MeanRevert
/// @notice Bets that a pool price displaced from the oracle price will revert to it.
/// @dev With d = poolTick - oracleTick, a = oracleTick floored to the spacing and p = poolTick floored to it:
///      - |d| <= threshold: symmetric base of `baseWidth` around the oracle tick, no limit.
///      - d > threshold (pool rich): the pool should fall back toward the oracle. The limit fills the gap above the
///        oracle and below the pool, [a + ts, p]. The pool tick is at or above it, so it holds only token1 and buys
///        token0 back as the price reverts down through it, earning fees on the reversion flow.
///      - d < -threshold (pool cheap): the mirror image, [p + ts, a]. It holds only token0 and sells it as the
///        price reverts up.
///      The limit's near edge is always within one spacing of the oracle tick (guardrail maxOffset). It is capped at
///      `maxLimitWidth` by trimming the far (pool-side) edge, and dropped when the gap is narrower than
///      `minLimitWidth` or leaves the usable ticks. The base is always symmetric. No external reads.
contract MeanRevert is IDarwinStrategy {
    error BadWidths();
    error BadThreshold();

    /// @notice Base width in ticks (rounded up to an even number of spacings).
    int24 public immutable baseWidth;
    /// @notice |poolTick - oracleTick| above which the pool counts as displaced, in ticks.
    int24 public immutable threshold;
    /// @notice Narrowest limit worth placing, in ticks (rounded up to whole spacings).
    int24 public immutable minLimitWidth;
    /// @notice Widest limit, in ticks (rounded down to whole spacings).
    int24 public immutable maxLimitWidth;

    /// @param baseWidth_ base width in ticks (> 0)
    /// @param threshold_ displacement threshold in ticks (>= 0)
    /// @param minLimitWidth_ narrowest limit in ticks (> 0)
    /// @param maxLimitWidth_ widest limit in ticks (>= minLimitWidth_)
    constructor(int24 baseWidth_, int24 threshold_, int24 minLimitWidth_, int24 maxLimitWidth_) {
        if (baseWidth_ <= 0 || minLimitWidth_ <= 0 || maxLimitWidth_ < minLimitWidth_) revert BadWidths();
        if (threshold_ < 0) revert BadThreshold();
        baseWidth = baseWidth_;
        threshold = threshold_;
        minLimitWidth = minLimitWidth_;
        maxLimitWidth = maxLimitWidth_;
    }

    /// @inheritdoc IDarwinStrategy
    function proposeRanges(bytes32, int24 oracleTick, int24 poolTick, int24 tickSpacing)
        external
        view
        returns (RangeProposal memory r)
    {
        int256 ts = tickSpacing;
        r = StrategyLib.base(oracleTick, tickSpacing, StrategyLib.ceilDiv(baseWidth, ts * 2), 0);

        int256 d = int256(poolTick) - int256(oracleTick);
        if (d <= threshold && d >= -int256(threshold)) return r;

        int256 minUnits = StrategyLib.ceilDiv(minLimitWidth, ts);
        int256 maxUnits = maxLimitWidth / ts;
        if (maxUnits < minUnits) return r;

        int256 a = StrategyLib.floorTick(oracleTick, ts);
        int256 p = StrategyLib.floorTick(poolTick, ts);
        int256 lower;
        int256 upper;
        if (d > 0) {
            lower = a + ts; // > oracleTick
            upper = p; // <= poolTick
            if (upper - lower > maxUnits * ts) upper = lower + maxUnits * ts;
        } else {
            upper = a; // <= oracleTick
            lower = p + ts; // > poolTick
            if (upper - lower > maxUnits * ts) lower = upper - maxUnits * ts;
        }
        if (upper - lower < minUnits * ts) return r;
        StrategyLib.setLimit(r, lower, upper, tickSpacing);
    }
}
