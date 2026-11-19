// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

import {IOracleAdapter} from "../../src/interfaces/IOracleAdapter.sol";
import {AggregatorV3Interface} from "../../src/interfaces/AggregatorV3Interface.sol";
import {ChainlinkOracleAdapter} from "../../src/oracle/ChainlinkOracleAdapter.sol";
import {MockAggregator} from "../utils/mocks/MockAggregator.sol";

contract ChainlinkOracleAdapterTest is Test {
    uint256 constant T0 = 1_700_000_000;
    uint256 constant AGE0 = 3600; // ETH/USD-style deviation feed
    uint256 constant AGE1 = 90_000; // USDC/USD-style 24 h heartbeat + buffer
    uint256 constant GRACE = 3600;

    // floor(sqrt(P) * 2^96), computed off-chain with 100-digit decimal arithmetic.
    // P = 1800e6 / 1e18 = 1.8e-9 (token0 = WETH, token1 = USDC)
    uint160 constant REF_WETH_USDC = 3361366258487168395123916;
    // P = 1e18 / 1800e6 (token0 = USDC, token1 = WETH)
    uint160 constant REF_USDC_WETH = 1867425699159537997291064607581939;
    // P = 2e36 / 3 (high-precision path)
    uint160 constant REF_HIGH = 64689523806083061751132589430735243656339667377;

    MockAggregator f0;
    MockAggregator f1;
    MockAggregator seq;

    function setUp() public {
        vm.warp(T0);
        f0 = new MockAggregator(8);
        f1 = new MockAggregator(8);
        seq = new MockAggregator(0);
        f0.setAnswer(1800e8);
        f1.setAnswer(1e8);
        seq.setRound(1, 0, T0 - 1 days, T0 - 1 days, 1);
    }

    // ------------------------------------------------------------------ helpers

    function _adapter(uint8 d0, uint8 d1) internal returns (ChainlinkOracleAdapter) {
        return new ChainlinkOracleAdapter(f0, f1, d0, d1, AGE0, AGE1, AggregatorV3Interface(address(0)), 0);
    }

    function _adapterSeq(uint8 d0, uint8 d1) internal returns (ChainlinkOracleAdapter) {
        return new ChainlinkOracleAdapter(f0, f1, d0, d1, AGE0, AGE1, seq, GRACE);
    }

    /// @dev Independent exact rational: a0 * 10^(fd1 + d1) / (a1 * 10^(fd0 + d0)).
    function _refRatio(uint256 a0, uint256 a1, uint8 fd0, uint8 fd1, uint8 d0, uint8 d1)
        internal
        pure
        returns (uint256 num, uint256 den)
    {
        num = a0 * 10 ** (uint256(fd1) + d1);
        den = a1 * 10 ** (uint256(fd0) + d0);
    }

    /// @dev Asserts s is the sqrt price of num/den: exact floor-sqrt in the low regime, <= 1e-15 relative above it.
    function _assertSqrtOf(uint256 s, uint256 num, uint256 den) internal pure {
        if (num / den < 1 << 64) {
            uint256 p192 = FullMath.mulDiv(num, 1 << 192, den);
            // s^2 <= p192 < (s+1)^2, written without overflow
            assertLe(s, p192 / s, "s^2 > p");
            assertLt(p192 / (s + 1), s + 1, "(s+1)^2 <= p");
        } else {
            // compare in Q128: s^2 / 2^64 vs num * 2^128 / den
            uint256 lhs = FullMath.mulDiv(s, s, 1 << 64);
            uint256 rhs = FullMath.mulDiv(num, 1 << 128, den);
            assertLe(lhs, rhs, "rounded up");
            assertApproxEqRel(lhs, rhs, 1e3, "rel err > 1e-15");
        }
    }

    function _assertConsistent(ChainlinkOracleAdapter a) internal view {
        bool fresh = a.isFresh();
        try a.sqrtPriceX96() returns (uint160) {
            assertTrue(fresh, "price returned while not fresh");
        } catch (bytes memory err) {
            assertFalse(fresh, "reverted while fresh");
            assertEq(bytes4(err), IOracleAdapter.StaleOracle.selector, "not StaleOracle");
        }
    }

    function _assertStale(ChainlinkOracleAdapter a) internal {
        assertFalse(a.isFresh());
        vm.expectRevert(IOracleAdapter.StaleOracle.selector);
        a.sqrtPriceX96();
    }

    // ------------------------------------------------------------------ constructor

    function test_constructor_storesImmutables() public {
        f0.setDecimals(18);
        ChainlinkOracleAdapter a = _adapterSeq(18, 6);
        assertEq(address(a.feed0()), address(f0));
        assertEq(address(a.feed1()), address(f1));
        assertEq(address(a.sequencerFeed()), address(seq));
        assertEq(a.feed0Decimals(), 18);
        assertEq(a.feed1Decimals(), 8);
        assertEq(a.token0Decimals(), 18);
        assertEq(a.token1Decimals(), 6);
        assertEq(a.maxAge0(), AGE0);
        assertEq(a.maxAge1(), AGE1);
        assertEq(a.gracePeriod(), GRACE);
        // numExp = 8 + 6 = 14, denExp = 18 + 18 = 36
        assertEq(a.numScale(), 1);
        assertEq(a.denScale(), 1e22);
    }

    function test_constructor_reverts() public {
        vm.expectRevert(ChainlinkOracleAdapter.InvalidFeed.selector);
        new ChainlinkOracleAdapter(AggregatorV3Interface(address(0)), f1, 18, 6, AGE0, AGE1, seq, 0);
        vm.expectRevert(ChainlinkOracleAdapter.InvalidFeed.selector);
        new ChainlinkOracleAdapter(f0, AggregatorV3Interface(address(0)), 18, 6, AGE0, AGE1, seq, 0);
        vm.expectRevert(ChainlinkOracleAdapter.InvalidMaxAge.selector);
        new ChainlinkOracleAdapter(f0, f1, 18, 6, 0, AGE1, seq, 0);
        vm.expectRevert(ChainlinkOracleAdapter.InvalidMaxAge.selector);
        new ChainlinkOracleAdapter(f0, f1, 18, 6, AGE0, 0, seq, 0);
        vm.expectRevert(ChainlinkOracleAdapter.InvalidDecimals.selector);
        new ChainlinkOracleAdapter(f0, f1, 19, 6, AGE0, AGE1, seq, 0);
        vm.expectRevert(ChainlinkOracleAdapter.InvalidDecimals.selector);
        new ChainlinkOracleAdapter(f0, f1, 18, 19, AGE0, AGE1, seq, 0);
        f1.setDecimals(19);
        vm.expectRevert(ChainlinkOracleAdapter.InvalidDecimals.selector);
        new ChainlinkOracleAdapter(f0, f1, 18, 6, AGE0, AGE1, seq, 0);
    }

    // ------------------------------------------------------------------ reference prices

    function test_price_wethToken0_usdcToken1() public {
        ChainlinkOracleAdapter a = _adapter(18, 6);
        uint160 s = a.sqrtPriceX96();
        assertEq(s, REF_WETH_USDC);
        // log_1.0001(1.8e-9) = -201364.859..., so the tick is -201365
        assertEq(TickMath.getTickAtSqrtPrice(s), -201365);
        // 1.8e-9 = 18 / 1e10
        _assertSqrtOf(s, 18, 1e10);
    }

    function test_price_usdcToken0_wethToken1() public {
        f0.setAnswer(1e8); // token0 = USDC
        f1.setAnswer(1800e8); // token1 = WETH
        ChainlinkOracleAdapter a = _adapter(6, 18);
        uint160 s = a.sqrtPriceX96();
        assertEq(s, REF_USDC_WETH);
        assertEq(TickMath.getTickAtSqrtPrice(s), 201364);
        // 1e18 / 1800e6 = 1e12 / 1800
        _assertSqrtOf(s, 1e12, 1800);
    }

    function test_price_unichainMainnet18DecimalEthFeed() public {
        f0.setDecimals(18);
        f0.setAnswer(1800e18);
        ChainlinkOracleAdapter a = _adapter(18, 6);
        assertEq(a.sqrtPriceX96(), REF_WETH_USDC);
    }

    function test_price_highRegime() public {
        // P = (2e30 / 1e8) / (3 / 1e8) * 10^(6 - 0) = 2e36 / 3 (above 2^64, so the Q128 path)
        f0.setAnswer(2e30);
        f1.setAnswer(3);
        ChainlinkOracleAdapter a = _adapter(0, 6);
        uint160 s = a.sqrtPriceX96();
        assertLe(s, REF_HIGH);
        assertLe(REF_HIGH - s, 1 << 32);
        _assertSqrtOf(s, 2e36, 3);
    }

    function test_price_decimalMixes() public {
        uint8[3] memory ds = [6, 8, 18];
        for (uint256 k; k < 3; ++k) {
            for (uint256 l; l < 3; ++l) {
                (uint8 d0, uint8 d1) = (ds[k], ds[l]);
                // 1 whole token0 = $3, 1 whole token1 = $2 => P_raw = 1.5 * 10^(d1 - d0)
                uint256 num = d1 >= d0 ? 3 * 10 ** uint256(d1 - d0) : 3;
                uint256 den = d1 >= d0 ? 2 : 2 * 10 ** uint256(d0 - d1);
                uint160 expected;
                for (uint256 i; i < 3; ++i) {
                    for (uint256 j; j < 3; ++j) {
                        (uint8 fd0, uint8 fd1) = (ds[i], ds[j]);
                        f0.setDecimals(fd0);
                        f1.setDecimals(fd1);
                        f0.setAnswer(int256(3 * 10 ** uint256(fd0)));
                        f1.setAnswer(int256(2 * 10 ** uint256(fd1)));
                        uint160 s = _adapter(d0, d1).sqrtPriceX96();
                        _assertSqrtOf(s, num, den);
                        // feed decimals must not matter: the same token decimals give the same price
                        if (i == 0 && j == 0) expected = s;
                        else assertEq(s, expected);
                    }
                }
            }
        }
    }

    function test_views_priceRatioAndLatestAnswers() public {
        ChainlinkOracleAdapter a = _adapter(18, 6);
        (uint256 num, uint256 den) = a.priceRatio();
        // 1800e8 / (1e8 * 1e12)
        assertEq(num, 1800e8);
        assertEq(den, 1e20);
        vm.warp(T0 + 10);
        f1.setAnswer(99_990_000);
        (int256 a0, uint256 u0, int256 a1, uint256 u1) = a.latestAnswers();
        assertEq(a0, 1800e8);
        assertEq(u0, T0);
        assertEq(a1, 99_990_000);
        assertEq(u1, T0 + 10);
        f0.setAnswer(-1);
        vm.expectRevert(IOracleAdapter.StaleOracle.selector);
        a.priceRatio();
    }

    // ------------------------------------------------------------------ staleness

    function test_stale_feed1StaleFeed0Fresh() public {
        ChainlinkOracleAdapter a = _adapter(18, 6);
        f1.setUpdatedAt(T0 - AGE1 - 1);
        _assertStale(a);
    }

    function test_stale_maxAgeBoundaryPerFeed() public {
        ChainlinkOracleAdapter a = _adapter(18, 6);
        // feed0 exactly at maxAge0: fresh
        vm.warp(T0 + AGE0);
        f1.setAnswer(1e8);
        assertTrue(a.isFresh());
        assertEq(a.sqrtPriceX96(), REF_WETH_USDC);
        // one second later: stale
        vm.warp(T0 + AGE0 + 1);
        _assertStale(a);
        // feed1 has its own, longer window
        uint256 f1At = T0 + AGE0;
        vm.warp(f1At + AGE1);
        f0.setAnswer(1800e8);
        assertTrue(a.isFresh());
        vm.warp(f1At + AGE1 + 1);
        f0.setAnswer(1800e8);
        _assertStale(a);
    }

    function test_stale_updatedAtInFuture() public {
        ChainlinkOracleAdapter a = _adapter(18, 6);
        f0.setUpdatedAt(T0 + 1);
        _assertStale(a);
    }

    function test_stale_updatedAtZero() public {
        ChainlinkOracleAdapter a = _adapter(18, 6);
        f1.setUpdatedAt(0);
        _assertStale(a);
    }

    function test_stale_nonPositiveAnswer() public {
        ChainlinkOracleAdapter a = _adapter(18, 6);
        f0.setAnswer(0);
        _assertStale(a);
        f0.setAnswer(-1800e8);
        _assertStale(a);
        f0.setAnswer(type(int256).min);
        _assertStale(a);
        f0.setAnswer(1800e8);
        f1.setAnswer(0);
        _assertStale(a);
    }

    function test_stale_answerAboveCap() public {
        ChainlinkOracleAdapter a = _adapter(18, 6);
        f0.setAnswer(int256(uint256(type(uint128).max) + 1));
        _assertStale(a);
        f0.setAnswer(type(int256).max);
        _assertStale(a);
    }

    function test_stale_answeredInRoundBehind() public {
        ChainlinkOracleAdapter a = _adapter(18, 6);
        f0.setRound(10, 1800e8, T0, T0, 9);
        _assertStale(a);
        f0.setAnsweredInRound(10);
        assertTrue(a.isFresh());
    }

    function test_stale_feedReverts() public {
        ChainlinkOracleAdapter a = _adapter(18, 6);
        f1.setReverts(true);
        _assertStale(a);
    }

    // ------------------------------------------------------------------ sequencer

    function test_sequencer_disabled() public {
        ChainlinkOracleAdapter a = _adapter(18, 6);
        assertEq(address(a.sequencerFeed()), address(0));
        seq.setRound(2, 1, T0, T0, 2); // down, but not consulted
        assertTrue(a.isFresh());
    }

    function test_sequencer_upPastGrace() public {
        ChainlinkOracleAdapter a = _adapterSeq(18, 6);
        assertTrue(a.isFresh());
        assertEq(a.sqrtPriceX96(), REF_WETH_USDC);
    }

    function test_sequencer_down() public {
        ChainlinkOracleAdapter a = _adapterSeq(18, 6);
        seq.setRound(2, 1, T0 - 2 days, T0 - 2 days, 2);
        _assertStale(a);
    }

    function test_sequencer_withinGrace() public {
        ChainlinkOracleAdapter a = _adapterSeq(18, 6);
        // came back up GRACE - 1 seconds ago
        seq.setRound(3, 0, T0 - GRACE + 1, T0 - GRACE + 1, 3);
        _assertStale(a);
        // exactly GRACE seconds: trusted again
        vm.warp(T0 + 1);
        f0.setAnswer(1800e8);
        f1.setAnswer(1e8);
        assertTrue(a.isFresh());
    }

    function test_sequencer_invalidStartedAt() public {
        ChainlinkOracleAdapter a = _adapterSeq(18, 6);
        seq.setStartedAt(0);
        _assertStale(a);
        seq.setStartedAt(T0 + 1);
        _assertStale(a);
        seq.setStartedAt(T0 - GRACE);
        seq.setReverts(true);
        _assertStale(a);
    }

    // ------------------------------------------------------------------ range

    function test_outOfRange_highAndLow() public {
        // P = 1e30 * 1e8 * 1e18 / (1 * 1e8) = 1e48 > 2^128
        f0.setAnswer(1e30);
        f1.setAnswer(1);
        ChainlinkOracleAdapter hi = _adapter(0, 18);
        _assertStale(hi);
        // P = 1 / (1e30 * 1e18) = 1e-48 < 2^-128
        f0.setAnswer(1);
        f1.setAnswer(1e30);
        ChainlinkOracleAdapter lo = _adapter(18, 0);
        _assertStale(lo);
        // largest answers allowed, max decimal spread: P = (2^128 - 1) * 1e36 / 1: no overflow, just out of range
        f0.setAnswer(int256(uint256(type(uint128).max)));
        f1.setAnswer(1);
        f0.setDecimals(0);
        f1.setDecimals(18);
        ChainlinkOracleAdapter extreme =
            new ChainlinkOracleAdapter(f0, f1, 0, 18, AGE0, AGE1, AggregatorV3Interface(address(0)), 0);
        _assertStale(extreme);
        (uint256 num, uint256 den) = extreme.priceRatio();
        assertEq(num, uint256(type(uint128).max) * 1e36);
        assertEq(den, 1);
    }

    // ------------------------------------------------------------------ fuzz

    function testFuzz_priceMatchesExactRational(uint256 a0, uint256 a1, uint8 fd0, uint8 fd1, uint8 d0, uint8 d1)
        public
    {
        a0 = bound(a0, 1, 1e30);
        a1 = bound(a1, 1, 1e30);
        fd0 = uint8(bound(fd0, 0, 18));
        fd1 = uint8(bound(fd1, 0, 18));
        d0 = uint8(bound(d0, 0, 18));
        d1 = uint8(bound(d1, 0, 18));
        (uint256 num, uint256 den) = _refRatio(a0, a1, fd0, fd1, d0, d1);
        // keep clear of the range edges: 2^-126 < P < 2^126
        vm.assume(num / den < 1 << 126);
        vm.assume(num / den >= 1 << 64 || FullMath.mulDiv(num, 1 << 192, den) > 1 << 66);

        f0.setDecimals(fd0);
        f1.setDecimals(fd1);
        f0.setAnswer(int256(a0));
        f1.setAnswer(int256(a1));
        ChainlinkOracleAdapter a = _adapter(d0, d1);
        assertTrue(a.isFresh());
        _assertSqrtOf(a.sqrtPriceX96(), num, den);
    }

    function testFuzz_monotonicInToken0Price(uint256 a0, uint256 bump, uint256 a1, uint8 d0, uint8 d1) public {
        a0 = bound(a0, 1, 1e24);
        bump = bound(bump, 1, 1e24);
        a1 = bound(a1, 1, 1e24);
        d0 = uint8(bound(d0, 0, 18));
        d1 = uint8(bound(d1, 0, 18));
        ChainlinkOracleAdapter a = _adapter(d0, d1);

        f0.setAnswer(int256(a0));
        f1.setAnswer(int256(a1));
        bool freshLo = a.isFresh();
        f0.setAnswer(int256(a0 + bump));
        bool freshHi = a.isFresh();
        vm.assume(freshLo && freshHi);
        uint160 hi = a.sqrtPriceX96();
        f0.setAnswer(int256(a0));
        uint160 lo = a.sqrtPriceX96();
        assertGe(hi, lo);
        // at least a 1% move must strictly raise the price
        if (bump * 100 >= a0) assertGt(hi, lo);
    }

    function testFuzz_isFreshMatchesSqrtPrice(
        int256 a0,
        int256 a1,
        uint256 age0,
        uint256 age1,
        uint8 d0,
        uint8 d1,
        int256 seqAnswer,
        uint256 seqAge,
        uint80 roundLag
    ) public {
        a0 = bound(a0, -1e8, 1e30);
        a1 = bound(a1, -1e8, 1e30);
        d0 = uint8(bound(d0, 0, 18));
        d1 = uint8(bound(d1, 0, 18));
        age0 = bound(age0, 0, 2 * AGE1);
        age1 = bound(age1, 0, 2 * AGE1);
        seqAge = bound(seqAge, 0, 2 * GRACE);
        seqAnswer = bound(seqAnswer, -1, 2);
        roundLag = uint80(bound(roundLag, 0, 2));
        vm.warp(T0 + 3 * AGE1);
        f0.setRound(5, a0, block.timestamp - age0, block.timestamp - age0, 5 - roundLag);
        f1.setRound(7, a1, block.timestamp - age1, block.timestamp - age1, 7);
        seq.setRound(1, seqAnswer, block.timestamp - seqAge, block.timestamp - seqAge, 1);
        ChainlinkOracleAdapter a = _adapterSeq(d0, d1);
        _assertConsistent(a);
        // freshness implies every check passed
        if (a.isFresh()) {
            assertGt(a0, 0);
            assertGt(a1, 0);
            assertLe(age0, AGE0);
            assertLe(age1, AGE1);
            assertEq(seqAnswer, 0);
            assertGe(seqAge, GRACE);
            assertEq(roundLag, 0);
        }
    }

    function testFuzz_stalenessBoundary(uint256 age0, uint256 age1) public {
        age0 = bound(age0, 0, 3 * AGE0);
        age1 = bound(age1, 0, 3 * AGE1);
        vm.warp(T0 + 4 * AGE1);
        f0.setRound(1, 1800e8, block.timestamp - age0, block.timestamp - age0, 1);
        f1.setRound(1, 1e8, block.timestamp - age1, block.timestamp - age1, 1);
        ChainlinkOracleAdapter a = _adapter(18, 6);
        assertEq(a.isFresh(), age0 <= AGE0 && age1 <= AGE1);
        _assertConsistent(a);
    }
}
