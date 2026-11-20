// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IDarwinStrategy} from "../interfaces/IDarwinStrategy.sol";
import {IDarwinTape} from "../interfaces/IDarwinTape.sol";
import {StrategyLib} from "./StrategyLib.sol";

/// @title MomentumSkew
/// @notice Leans the base range into the prevailing trend and adds a one-sided limit range on the trend side.
/// @dev Trend = twapTick(shortWindow) - twapTick(longWindow), both read from the tape with a hard gas stipend.
///      - trend > threshold (uptrend): the base centre moves up by `skew` (quantised down to whole spacings and kept at
///        least one spacing short of the half-width), so more of the base sits above the oracle tick while it still
///        contains it; a limit of `limitWidth` (rounded up to whole spacings) starts one spacing above the floored
///        oracle tick.
///      - trend < -threshold (downtrend): the mirror image, with the limit ending at the floored oracle tick.
///      - otherwise, or if either tape read fails: a symmetric base and no limit.
///      The base centre is at most `skew` ticks from the oracle tick and the limit's near edge at most one spacing,
///      so the pool's maxOffset only needs to be >= max(skew, tickSpacing).
contract MomentumSkew is IDarwinStrategy {
    error ZeroTape();
    error BadWindows();
    error BadWidths();
    error BadThreshold();

    /// @notice Gas forwarded to each of the two tape reads (about 38k each on a cold full buffer). A tape that burns
    ///         both stipends still leaves this strategy inside the hook's 100k budget.
    uint256 public constant TAPE_GAS = 45_000;

    /// @notice The tape (normally the Darwin hook) that reports TWAPs.
    IDarwinTape public immutable tape;
    /// @notice Fast TWAP window, in seconds.
    uint32 public immutable shortWindow;
    /// @notice Slow TWAP window, in seconds.
    uint32 public immutable longWindow;
    /// @notice Base width in ticks (rounded up to an even number of spacings).
    int24 public immutable baseWidth;
    /// @notice How far the base centre moves into the trend, in ticks.
    int24 public immutable skew;
    /// @notice Limit range width in ticks (rounded up to whole spacings).
    int24 public immutable limitWidth;
    /// @notice Minimum |short TWAP - long TWAP|, in ticks, that counts as a trend.
    int24 public immutable threshold;

    /// @param tape_ tape to read TWAPs from
    /// @param shortWindow_ fast window in seconds (> 0)
    /// @param longWindow_ slow window in seconds (> shortWindow_)
    /// @param baseWidth_ base width in ticks (> 0)
    /// @param skew_ centre shift into the trend in ticks (0 <= skew_ < baseWidth_ / 2)
    /// @param limitWidth_ limit width in ticks (> 0)
    /// @param threshold_ trend threshold in ticks (>= 0)
    constructor(
        IDarwinTape tape_,
        uint32 shortWindow_,
        uint32 longWindow_,
        int24 baseWidth_,
        int24 skew_,
        int24 limitWidth_,
        int24 threshold_
    ) {
        if (address(tape_) == address(0)) revert ZeroTape();
        if (shortWindow_ == 0 || longWindow_ <= shortWindow_) revert BadWindows();
        if (baseWidth_ <= 0 || skew_ < 0 || int256(skew_) * 2 >= baseWidth_ || limitWidth_ <= 0) revert BadWidths();
        if (threshold_ < 0) revert BadThreshold();
        tape = tape_;
        shortWindow = shortWindow_;
        longWindow = longWindow_;
        baseWidth = baseWidth_;
        skew = skew_;
        limitWidth = limitWidth_;
        threshold = threshold_;
    }

    /// @notice The trend signal: +1 up, -1 down, 0 flat or unknown (a failed tape read counts as flat).
    /// @param poolId the Darwin pool
    function trend(bytes32 poolId) public view returns (int256) {
        (bool okShort, int24 fast) = StrategyLib.readTwap(tape, poolId, shortWindow, TAPE_GAS);
        if (!okShort) return 0;
        (bool okLong, int24 slow) = StrategyLib.readTwap(tape, poolId, longWindow, TAPE_GAS);
        if (!okLong) return 0;
        int256 d = int256(fast) - int256(slow);
        if (d > threshold) return 1;
        if (d < -int256(threshold)) return -1;
        return 0;
    }

    /// @inheritdoc IDarwinStrategy
    function proposeRanges(bytes32 poolId, int24 oracleTick, int24, int24 tickSpacing)
        external
        view
        returns (RangeProposal memory r)
    {
        int256 ts = tickSpacing;
        int256 half = StrategyLib.ceilDiv(baseWidth, ts * 2);
        int256 t = trend(poolId);
        if (t == 0) return StrategyLib.base(oracleTick, tickSpacing, half, 0);

        int256 shift = skew / ts;
        if (shift > half - 1) shift = half - 1;
        r = StrategyLib.base(oracleTick, tickSpacing, half, t * shift);
        if (int256(r.baseUpper) - r.baseLower != half * ts * 2) return r; // base fell back to full range: no limit

        int256 a = StrategyLib.floorTick(oracleTick, ts);
        int256 span = StrategyLib.ceilDiv(limitWidth, ts) * ts;
        if (t > 0) StrategyLib.setLimit(r, a + ts, a + ts + span, tickSpacing);
        else StrategyLib.setLimit(r, a - span, a, tickSpacing);
    }
}
