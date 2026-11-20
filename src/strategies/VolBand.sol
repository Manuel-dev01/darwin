// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IDarwinStrategy} from "../interfaces/IDarwinStrategy.sol";
import {IDarwinTape} from "../interfaces/IDarwinTape.sol";
import {StrategyLib} from "./StrategyLib.sol";

/// @title VolBand
/// @notice A symmetric base whose width tracks realized volatility: width = clamp(k * sigma, minWidth, maxWidth).
/// @dev sigma is `tape.sigmaTicks(poolId, window)`, read with a hard gas stipend so a broken tape cannot consume the
///      hook's 100k strategy budget. If the read fails (revert, out of gas, malformed return) or sigma == 0 (no tape
///      history yet), the band falls back to `maxWidth`: with no volatility estimate the widest allowed band is the
///      conservative choice, because a too-narrow band is the one that goes out of range and stops earning.
///      The width is quantised to an even number of tick spacings inside [minWidth, maxWidth] and centred on the
///      oracle tick floored to the spacing, so the base always contains the oracle tick and its centre is less than
///      one spacing from it. No limit range.
contract VolBand is IDarwinStrategy {
    error ZeroTape();
    error ZeroWindow();
    error ZeroK();
    error BadWidths();

    /// @notice Gas forwarded to the tape read. The real tape costs about 38k cold on a full 1024-slot buffer.
    uint256 public constant TAPE_GAS = 60_000;

    /// @notice The tape (normally the Darwin hook) that reports realized volatility.
    IDarwinTape public immutable tape;
    /// @notice Lookback window for sigma, in seconds.
    uint32 public immutable window;
    /// @notice Width multiplier on sigma, in hundredths (250 = 2.5 sigma).
    uint16 public immutable kTimes100;
    /// @notice Narrowest base width, in ticks.
    int24 public immutable minWidth;
    /// @notice Widest base width, in ticks; also the fallback width.
    int24 public immutable maxWidth;

    /// @param tape_ tape to read sigma from
    /// @param window_ sigma lookback in seconds (> 0)
    /// @param kTimes100_ width multiplier on sigma in hundredths (> 0)
    /// @param minWidth_ narrowest width in ticks (> 0)
    /// @param maxWidth_ widest width in ticks (>= minWidth_)
    constructor(IDarwinTape tape_, uint32 window_, uint16 kTimes100_, int24 minWidth_, int24 maxWidth_) {
        if (address(tape_) == address(0)) revert ZeroTape();
        if (window_ == 0) revert ZeroWindow();
        if (kTimes100_ == 0) revert ZeroK();
        if (minWidth_ <= 0 || maxWidth_ < minWidth_) revert BadWidths();
        tape = tape_;
        window = window_;
        kTimes100 = kTimes100_;
        minWidth = minWidth_;
        maxWidth = maxWidth_;
    }

    /// @notice Target base width in ticks for a given sigma, before tick-spacing quantisation.
    /// @param sigma realized volatility in ticks; 0 selects the fallback (maxWidth)
    function widthFor(uint256 sigma) public view returns (int256) {
        if (sigma == 0) return maxWidth;
        // any sigma this large clamps to maxWidth (k >= 0.01); skipping the multiply keeps garbage from overflowing
        if (sigma > type(uint128).max) return maxWidth;
        uint256 w = sigma * kTimes100 / 100;
        if (w < uint256(int256(minWidth))) return minWidth;
        if (w > uint256(int256(maxWidth))) return maxWidth;
        return int256(w);
    }

    /// @inheritdoc IDarwinStrategy
    function proposeRanges(bytes32 poolId, int24 oracleTick, int24, int24 tickSpacing)
        external
        view
        returns (RangeProposal memory)
    {
        (bool ok, uint256 sigma) = StrategyLib.readSigma(tape, poolId, window, TAPE_GAS);
        int256 width = widthFor(ok ? sigma : 0);

        int256 twoTs = int256(tickSpacing) * 2;
        int256 lo = StrategyLib.ceilDiv(minWidth, twoTs);
        if (lo < 1) lo = 1;
        int256 hi = maxWidth / twoTs;
        if (hi < lo) return StrategyLib.fullRange(tickSpacing); // [minWidth, maxWidth] holds no even spacing count
        int256 half = width / twoTs;
        if (half < lo) half = lo;
        else if (half > hi) half = hi;
        return StrategyLib.base(oracleTick, tickSpacing, half, 0);
    }
}
