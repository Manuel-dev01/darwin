// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

import {ShareMath} from "../../src/libraries/ShareMath.sol";
import {PriceMath} from "../../src/libraries/PriceMath.sol";
import {MarkToOracle} from "../../src/libraries/MarkToOracle.sol";

contract MathHarness {
    function checkDeviation(uint160 a, uint160 b, uint16 bps) external pure {
        PriceMath.checkDeviation(a, b, bps);
    }
}

contract ShareMathTest is Test {
    uint256 constant V = ShareMath.VIRTUAL_SHARES;

    function test_firstDeposit() public pure {
        assertEq(ShareMath.sharesForValue(1000, 0, 0), 1000 * V);
    }

    function test_proportionalAfterFirst() public pure {
        uint256 s = ShareMath.sharesForValue(1e18, 0, 0);
        // second deposit of equal value at equal NAV gets the same shares, minus rounding toward the vault
        uint256 s2 = ShareMath.sharesForValue(1e18, s, 1e18);
        assertLe(s2, s);
        assertGe(s2, s - V);
    }

    function testFuzz_sharesRoundDown(uint256 value, uint256 supply, uint256 nav) public pure {
        value = bound(value, 0, 1e36);
        supply = bound(supply, 0, 1e36);
        nav = bound(nav, 0, 1e36);
        uint256 s = ShareMath.sharesForValue(value, supply, nav);
        // s <= value * (supply + V) / (nav + 1), i.e. s * (nav + 1) <= value * (supply + V)
        assertLe(FullMath.mulDiv(s, nav + 1, 1), FullMath.mulDiv(value, supply + V, 1));
    }

    function testFuzz_portionRoundsDown(uint256 amount, uint256 shares, uint256 supply) public pure {
        amount = bound(amount, 0, type(uint128).max);
        supply = bound(supply, 1, 1e36);
        shares = bound(shares, 0, supply);
        uint256 p = ShareMath.portion(amount, shares, supply);
        assertLe(p, amount);
        assertLe(FullMath.mulDiv(p, supply + V, 1), FullMath.mulDiv(amount, shares, 1));
    }

    /// Splitting a withdrawal can never yield more than withdrawing at once (no Bunni-style extraction).
    function testFuzz_splitPortionsNeverExceedWhole(uint256 amount, uint256 x, uint256 y, uint256 supply) public pure {
        amount = bound(amount, 0, type(uint128).max);
        supply = bound(supply, 2, 1e40);
        x = bound(x, 1, supply - 1);
        y = bound(y, 1, supply - x);
        // withdraw x from (amount, supply), then y from the remainder
        uint256 px = ShareMath.portion(amount, x, supply);
        uint256 py = ShareMath.portion(amount - px, y, supply - x);
        uint256 whole = ShareMath.portion(amount, x + y, supply);
        assertLe(px + py, whole + 1); // at most 1 wei of rounding noise, never a systematic gain
        assertLe(px + py, FullMath.mulDiv(amount, x + y, supply) + 1);
    }

    function testFuzz_depositThenValueNeverProfits(uint256 value, uint256 supply, uint256 nav) public pure {
        value = bound(value, 0, 1e30);
        nav = bound(nav, 1, 1e30);
        supply = bound(supply, 1, nav * 1e6); // realistic: supply ~ nav * VIRTUAL_SHARES
        uint256 s = ShareMath.sharesForValue(value, supply, nav);
        uint256 back = ShareMath.valueForShares(s, supply + s, nav + value);
        assertLe(back, value + 1);
    }
}

contract PriceMathTest is Test {
    MathHarness h = new MathHarness();

    function test_valueAtParity() public pure {
        assertEq(PriceMath.value(5e18, 7e18, Constants.SQRT_PRICE_1_1), 12e18);
    }

    function test_valueAtFour() public pure {
        assertEq(PriceMath.token0InToken1(1e18, Constants.SQRT_PRICE_4_1), 4e18);
        assertEq(PriceMath.token0InToken1(1e18, Constants.SQRT_PRICE_1_4), 0.25e18);
    }

    function testFuzz_token0InToken1MatchesTickPrice(int24 tick, uint128 amount) public pure {
        tick = int24(bound(tick, -200_000, 200_000));
        uint160 sp = TickMath.getSqrtPriceAtTick(tick);
        uint256 v = PriceMath.token0InToken1(amount, sp);
        // exact single-rounding reference: floor(amount * sp^2 / 2^192)
        uint256 ref = FullMath.mulDiv(amount, uint256(sp) * uint256(sp), 1 << 192);
        assertEq(v, ref);
    }

    function test_deviationWithinBandPasses() public view {
        h.checkDeviation(TickMath.getSqrtPriceAtTick(40), TickMath.getSqrtPriceAtTick(0), 50);
        h.checkDeviation(TickMath.getSqrtPriceAtTick(-40), TickMath.getSqrtPriceAtTick(0), 50);
    }

    function test_deviationOutsideBandReverts() public {
        vm.expectRevert();
        h.checkDeviation(TickMath.getSqrtPriceAtTick(60), TickMath.getSqrtPriceAtTick(0), 50);
        vm.expectRevert();
        h.checkDeviation(TickMath.getSqrtPriceAtTick(-60), TickMath.getSqrtPriceAtTick(0), 50);
    }
}

contract MarkToOracleTest is Test {
    function testFuzz_amountsAtMatchesReference(int24 tick, int24 lo, int24 width, uint128 liq) public pure {
        lo = int24(bound(lo, -800_000, 800_000));
        width = int24(bound(width, 1, 80_000));
        int24 hi = lo + width;
        vm.assume(hi <= TickMath.MAX_TICK);
        tick = int24(bound(tick, TickMath.MIN_TICK, TickMath.MAX_TICK - 1));
        liq = uint128(bound(liq, 0, 1e30));
        uint160 sp = TickMath.getSqrtPriceAtTick(tick);
        (uint256 a0, uint256 a1) = MarkToOracle.amountsAt(sp, lo, hi, liq);
        (uint256 r0, uint256 r1) = LiquidityAmounts.getAmountsForLiquidity(
            sp, TickMath.getSqrtPriceAtTick(lo), TickMath.getSqrtPriceAtTick(hi), liq
        );
        assertApproxEqAbs(a0, r0, 1);
        assertApproxEqAbs(a1, r1, 1);
    }

    function test_belowRangeIsAllToken0() public pure {
        (uint256 a0, uint256 a1) = MarkToOracle.amountsAt(TickMath.getSqrtPriceAtTick(-1000), -600, 600, 1e18);
        assertGt(a0, 0);
        assertEq(a1, 0);
    }

    function test_aboveRangeIsAllToken1() public pure {
        (uint256 a0, uint256 a1) = MarkToOracle.amountsAt(TickMath.getSqrtPriceAtTick(1000), -600, 600, 1e18);
        assertEq(a0, 0);
        assertGt(a1, 0);
    }

    function test_zeroLiquidity() public pure {
        (uint256 a0, uint256 a1) = MarkToOracle.amountsAt(Constants.SQRT_PRICE_1_1, -600, 600, 0);
        assertEq(a0 + a1, 0);
    }
}
