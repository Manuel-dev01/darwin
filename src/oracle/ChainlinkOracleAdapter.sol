// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";

import {IOracleAdapter} from "../interfaces/IOracleAdapter.sol";
import {AggregatorV3Interface} from "../interfaces/AggregatorV3Interface.sol";

/// @title ChainlinkOracleAdapter
/// @notice Derives a pool-convention sqrtPriceX96 (token1 per token0, raw units) from two Chainlink USD feeds,
///         with per-feed staleness, answer sanity checks, an optional L2 sequencer uptime gate and a range check.
/// @dev The raw price is the exact rational `num / den` with
///      `num = answer0 * 10^(feed1Decimals + token1Decimals)` and `den = answer1 * 10^(feed0Decimals + token0Decimals)`.
///      The common power of ten is cancelled at construction, so only one side carries a scale of at most 10^36.
///      Answers are capped at 2^128 - 1, so `num` and `den` stay below 2^248 and never overflow.
///      Any failed check makes `isFresh()` return false and `sqrtPriceX96()` revert `StaleOracle`; feed values alone
///      can never cause a panic.
contract ChainlinkOracleAdapter is IOracleAdapter {
    /// @notice A feed address is zero.
    error InvalidFeed();
    /// @notice A token or feed decimals value exceeds `MAX_DECIMALS`.
    error InvalidDecimals();
    /// @notice A staleness window is zero.
    error InvalidMaxAge();

    /// @notice Largest token or feed decimals value supported.
    uint8 public constant MAX_DECIMALS = 18;
    /// @notice Largest feed answer accepted; anything above is treated as a broken feed.
    uint256 public constant MAX_ANSWER = type(uint128).max;

    /// @notice USD feed for token0 (price of one whole token0).
    AggregatorV3Interface public immutable feed0;
    /// @notice USD feed for token1 (price of one whole token1).
    AggregatorV3Interface public immutable feed1;
    /// @notice L2 sequencer uptime feed; address(0) disables the check.
    AggregatorV3Interface public immutable sequencerFeed;
    /// @notice `feed0.decimals()`, read at construction.
    uint8 public immutable feed0Decimals;
    /// @notice `feed1.decimals()`, read at construction.
    uint8 public immutable feed1Decimals;
    /// @notice ERC-20 decimals of token0.
    uint8 public immutable token0Decimals;
    /// @notice ERC-20 decimals of token1.
    uint8 public immutable token1Decimals;
    /// @notice Maximum age in seconds of feed0's latest update.
    uint256 public immutable maxAge0;
    /// @notice Maximum age in seconds of feed1's latest update.
    uint256 public immutable maxAge1;
    /// @notice Seconds the sequencer must have been up before prices are trusted again.
    uint256 public immutable gracePeriod;
    /// @notice Power of ten applied to answer0 (numerator), after cancelling the common factor.
    uint256 public immutable numScale;
    /// @notice Power of ten applied to answer1 (denominator), after cancelling the common factor.
    uint256 public immutable denScale;

    /// @param feed0_ USD feed for token0.
    /// @param feed1_ USD feed for token1.
    /// @param token0Decimals_ ERC-20 decimals of token0 (0..18).
    /// @param token1Decimals_ ERC-20 decimals of token1 (0..18).
    /// @param maxAge0_ Staleness window for feed0, in seconds (> 0).
    /// @param maxAge1_ Staleness window for feed1, in seconds (> 0).
    /// @param sequencerFeed_ Chainlink L2 sequencer uptime feed, or address(0) to disable.
    /// @param gracePeriod_ Seconds after the sequencer comes back up during which prices are not trusted.
    constructor(
        AggregatorV3Interface feed0_,
        AggregatorV3Interface feed1_,
        uint8 token0Decimals_,
        uint8 token1Decimals_,
        uint256 maxAge0_,
        uint256 maxAge1_,
        AggregatorV3Interface sequencerFeed_,
        uint256 gracePeriod_
    ) {
        if (address(feed0_) == address(0) || address(feed1_) == address(0)) revert InvalidFeed();
        if (maxAge0_ == 0 || maxAge1_ == 0) revert InvalidMaxAge();
        uint8 fd0 = feed0_.decimals();
        uint8 fd1 = feed1_.decimals();
        if (
            fd0 > MAX_DECIMALS || fd1 > MAX_DECIMALS || token0Decimals_ > MAX_DECIMALS || token1Decimals_ > MAX_DECIMALS
        ) {
            revert InvalidDecimals();
        }

        feed0 = feed0_;
        feed1 = feed1_;
        sequencerFeed = sequencerFeed_;
        feed0Decimals = fd0;
        feed1Decimals = fd1;
        token0Decimals = token0Decimals_;
        token1Decimals = token1Decimals_;
        maxAge0 = maxAge0_;
        maxAge1 = maxAge1_;
        gracePeriod = gracePeriod_;

        uint256 numExp = uint256(fd1) + token1Decimals_;
        uint256 denExp = uint256(fd0) + token0Decimals_;
        numScale = numExp > denExp ? 10 ** (numExp - denExp) : 1;
        denScale = denExp > numExp ? 10 ** (denExp - numExp) : 1;
    }

    /// @inheritdoc IOracleAdapter
    function sqrtPriceX96() external view returns (uint160) {
        (bool ok, uint160 sqrtP) = _sqrtPrice();
        if (!ok) revert StaleOracle();
        return sqrtP;
    }

    /// @inheritdoc IOracleAdapter
    function isFresh() external view returns (bool ok) {
        (ok,) = _sqrtPrice();
    }

    /// @notice Exact raw price token1/token0 as the rational `numerator / denominator`. Reverts `StaleOracle` if the
    ///         feeds or the sequencer fail their checks (the range check on the sqrt price is not applied here).
    function priceRatio() external view returns (uint256 numerator, uint256 denominator) {
        bool ok;
        (ok, numerator, denominator) = _ratio();
        if (!ok) revert StaleOracle();
    }

    /// @notice Unchecked latest answers and update times of both feeds, for monitoring.
    function latestAnswers()
        external
        view
        returns (int256 answer0, uint256 updatedAt0, int256 answer1, uint256 updatedAt1)
    {
        (, answer0,, updatedAt0,) = feed0.latestRoundData();
        (, answer1,, updatedAt1,) = feed1.latestRoundData();
    }

    /// @dev Full pipeline: sequencer, both feeds, then the sqrt price and its range check.
    function _sqrtPrice() internal view returns (bool, uint160) {
        (bool ok, uint256 num, uint256 den) = _ratio();
        if (!ok) return (false, 0);

        uint256 q = num / den;
        uint256 s;
        if (q < 1 << 64) {
            // ratio < 2^64, so floor(ratio * 2^192) < 2^256: exact floor(sqrt(ratio) * 2^96).
            s = FixedPointMathLib.sqrt(FullMath.mulDiv(num, 1 << 192, den));
        } else if (q < 1 << 128) {
            // ratio in [2^64, 2^128): go through Q128 and shift. The result is >= 2^128, so the floor error of at
            // most 2^32 is below 2^-96 relative.
            s = FixedPointMathLib.sqrt(FullMath.mulDiv(num, 1 << 128, den)) << 32;
        } else {
            return (false, 0);
        }
        if (s < TickMath.MIN_SQRT_PRICE || s >= TickMath.MAX_SQRT_PRICE) return (false, 0);
        return (true, uint160(s));
    }

    /// @dev Sequencer and feed checks, then the scaled numerator and denominator.
    function _ratio() internal view returns (bool, uint256 num, uint256 den) {
        if (!_sequencerUp()) return (false, 0, 0);
        (bool ok0, uint256 a0) = _answer(feed0, maxAge0);
        if (!ok0) return (false, 0, 0);
        (bool ok1, uint256 a1) = _answer(feed1, maxAge1);
        if (!ok1) return (false, 0, 0);
        // a <= 2^128 - 1 and scale <= 10^36 < 2^120, so neither product overflows; a1 > 0 so den > 0.
        return (true, a0 * numScale, a1 * denScale);
    }

    /// @dev Reads one feed and applies the freshness and sanity checks. A reverting feed counts as stale.
    function _answer(AggregatorV3Interface feed, uint256 maxAge) internal view returns (bool, uint256) {
        try feed.latestRoundData() returns (
            uint80 roundId, int256 answer, uint256, uint256 updatedAt, uint80 answeredInRound
        ) {
            if (answer <= 0 || uint256(answer) > MAX_ANSWER) return (false, 0);
            if (updatedAt == 0 || updatedAt > block.timestamp) return (false, 0);
            if (block.timestamp - updatedAt > maxAge) return (false, 0);
            if (answeredInRound < roundId) return (false, 0);
            return (true, uint256(answer));
        } catch {
            return (false, 0);
        }
    }

    /// @dev Chainlink L2 sequencer semantics: answer 0 = up, anything else = down. `startedAt` is when the status
    ///      last changed; prices are trusted only once the sequencer has been up for `gracePeriod` seconds.
    function _sequencerUp() internal view returns (bool) {
        if (address(sequencerFeed) == address(0)) return true;
        try sequencerFeed.latestRoundData() returns (uint80, int256 answer, uint256 startedAt, uint256, uint80) {
            if (answer != 0) return false;
            if (startedAt == 0 || startedAt > block.timestamp) return false;
            return block.timestamp - startedAt >= gracePeriod;
        } catch {
            return false;
        }
    }
}
