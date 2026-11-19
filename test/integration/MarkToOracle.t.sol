// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {DarwinTestBase} from "../utils/DarwinTestBase.sol";
import {MockStrategy} from "../utils/mocks/MockStrategy.sol";
import {DarwinHookHarness} from "../utils/mocks/DarwinHookHarness.sol";
import {PriceMath} from "../../src/libraries/PriceMath.sol";
import {Sleeve} from "../../src/types/DarwinTypes.sol";

/// @notice Mark-to-oracle valuation: matches an independent reference, includes uncollected fees exactly, and is
///         immune to pool-price manipulation.
contract MarkToOracleTest is DarwinTestBase {
    using StateLibrary for IPoolManager;

    DarwinHookHarness internal h;
    MockStrategy internal fullRange;
    MockStrategy internal narrow;
    PoolSwapTest internal swapper;
    uint8 internal sFull;
    uint8 internal sNarrow;

    function _hookArtifact() internal pure override returns (string memory) {
        return "DarwinHookHarness.sol:DarwinHookHarness";
    }

    function setUp() public override {
        vm.warp(1_000_000);
        super.setUp();
        h = DarwinHookHarness(address(hook));
        swapper = new PoolSwapTest(poolManager);
        IERC20(Currency.unwrap(c0)).approve(address(swapper), type(uint256).max);
        IERC20(Currency.unwrap(c1)).approve(address(swapper), type(uint256).max);

        _deposit(alice, 1000e18, 1000e18);
        fullRange = new MockStrategy();
        fullRange.set(TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 0, 0);
        narrow = new MockStrategy();
        narrow.set(-600, 600, 60, 660);
        sFull = hook.registerGenesisSleeve(key, address(0xA), fullRange, 0, 0);
        sNarrow = hook.registerGenesisSleeve(key, address(0xB), narrow, 0, 0);
        h.harnessFundSleeve(key, sFull, 400e18, 400e18);
        h.harnessFundSleeve(key, sNarrow, 300e18, 200e18);
        hook.rebalanceSleeve(key, sFull);
        hook.rebalanceSleeve(key, sNarrow);
    }

    /// Swap to an exact pool price (sqrtPriceLimitX96), like an arbitrageur or a manipulator.
    function _swapTo(uint160 target) internal {
        (uint160 cur,,,) = poolManager.getSlot0(pid);
        bool zeroForOne = target < cur;
        swapper.swap(
            key,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: -int256(1e30), sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// Independent reference: v4-core's test LiquidityAmounts at the oracle price, plus fees from raw fee growth.
    function _reference(uint8 sid, uint160 sp) internal view returns (uint256 v, uint256 fees0, uint256 fees1) {
        Sleeve memory s = hook.sleeve(pid, sid);
        uint256 a0 = s.idle0;
        uint256 a1 = s.idle1;
        for (uint256 i; i < s.nPos; ++i) {
            (uint256 r0, uint256 r1) = LiquidityAmounts.getAmountsForLiquidity(
                sp,
                TickMath.getSqrtPriceAtTick(s.pos[i].tickLower),
                TickMath.getSqrtPriceAtTick(s.pos[i].tickUpper),
                s.pos[i].liquidity
            );
            (uint128 l, uint256 last0, uint256 last1) = poolManager.getPositionInfo(
                pid, address(hook), s.pos[i].tickLower, s.pos[i].tickUpper, bytes32(uint256(sid))
            );
            (uint256 g0, uint256 g1) = poolManager.getFeeGrowthInside(pid, s.pos[i].tickLower, s.pos[i].tickUpper);
            uint256 f0;
            uint256 f1;
            unchecked {
                f0 = FullMath.mulDiv(l, g0 - last0, FixedPoint128.Q128);
                f1 = FullMath.mulDiv(l, g1 - last1, FixedPoint128.Q128);
            }
            a0 += r0 + f0;
            a1 += r1 + f1;
            fees0 += f0;
            fees1 += f1;
        }
        v = PriceMath.value(a0, a1, sp);
    }

    function _value(uint8 sid) internal view returns (uint256 v) {
        (v,,) = hook.sleeveValueAt(pid, sid, oracle.price());
    }

    function test_valuationMatchesReference() public {
        for (uint256 i; i < 6; ++i) {
            _swapTo(TickMath.getSqrtPriceAtTick(i % 2 == 0 ? int24(300) : int24(-300)));
        }
        _swapTo(Constants.SQRT_PRICE_1_1);
        uint160 sp = oracle.price();
        (uint256 refFull, uint256 f0,) = _reference(sFull, sp);
        (uint256 refNarrow,,) = _reference(sNarrow, sp);
        assertGt(f0, 0, "fees accrued");
        // the reference rounds independently (two floor paths): allow 2 wei per position
        assertApproxEqAbs(_value(sFull), refFull, 2);
        assertApproxEqAbs(_value(sNarrow), refNarrow, 4);
    }

    function testFuzz_valuationMatchesReferenceAtAnyOraclePrice(int24 oracleTick) public {
        oracleTick = int24(bound(oracleTick, -50_000, 50_000));
        uint160 sp = TickMath.getSqrtPriceAtTick(oracleTick);
        (uint256 refNarrow,,) = _reference(sNarrow, sp);
        (uint256 v,,) = hook.sleeveValueAt(pid, sNarrow, sp);
        assertApproxEqAbs(v, refNarrow, 4);
    }

    /// D4 exit criterion: push the pool price 20% while the oracle stays put. Principal valuation is unchanged
    /// exactly; the only change is the swap fees the manipulator paid (real revenue, credited exactly).
    function test_twentyPercentPoolPushLeavesScoresUnchanged() public {
        uint160 sp = oracle.price();
        (uint256 vFull0, uint256 ff0, uint256 ff1) = _reference(sFull, sp);
        (uint256 vNarrow0, uint256 nf0, uint256 nf1) = _reference(sNarrow, sp);
        uint256 scoreFull0 = _value(sFull);
        uint256 scoreNarrow0 = _value(sNarrow);
        (uint256 spotNaive0,,) = hook.sleeveValueAt(pid, sNarrow, _poolPrice());

        // push the pool price up 20% (sqrt price * sqrt(1.2))
        _swapTo(uint160(FullMath.mulDiv(Constants.SQRT_PRICE_1_1, 1_095_445_115, 1_000_000_000)));
        (, int24 pushedTick,,) = poolManager.getSlot0(pid);
        assertGe(pushedTick, 1820, "pool pushed ~20%");

        (uint256 vFull1, uint256 ff0b, uint256 ff1b) = _reference(sFull, sp);
        (uint256 vNarrow1, uint256 nf0b, uint256 nf1b) = _reference(sNarrow, sp);
        // principal part is identical: only fee growth moved
        assertEq(vFull1 - PriceMath.value(ff0b, ff1b, sp), vFull0 - PriceMath.value(ff0, ff1, sp), "full principal");
        assertEq(
            vNarrow1 - PriceMath.value(nf0b, nf1b, sp), vNarrow0 - PriceMath.value(nf0, nf1, sp), "narrow principal"
        );
        // the score moves by exactly the fees paid, never down
        uint256 scoreFull1 = _value(sFull);
        uint256 scoreNarrow1 = _value(sNarrow);
        assertGe(scoreFull1, scoreFull0);
        assertGe(scoreNarrow1, scoreNarrow0);
        assertApproxEqAbs(scoreFull1 - scoreFull0, PriceMath.value(ff0b - ff0, ff1b - ff1, sp), 4);
        assertApproxEqAbs(scoreNarrow1 - scoreNarrow0, PriceMath.value(nf0b - nf0, nf1b - nf1, sp), 6);
        // fees are tiny relative to the push: < 0.5% of value
        assertLt((scoreNarrow1 - scoreNarrow0) * 200, scoreNarrow0);

        // contrast: a naive valuation at the pool's spot price is moved materially by the same push
        (uint256 spotNaive1,,) = hook.sleeveValueAt(pid, sNarrow, _poolPrice());
        uint256 d = spotNaive1 > spotNaive0 ? spotNaive1 - spotNaive0 : spotNaive0 - spotNaive1;
        assertGt(d * 100, spotNaive0, "spot valuation moves > 1%");
    }

    /// Without fees in NAV, a depositor arriving after fees accrue would buy in cheap and withdraw a slice of them.
    function test_depositAfterFeesCannotCaptureThem() public {
        for (uint256 i; i < 10; ++i) {
            _swapTo(TickMath.getSqrtPriceAtTick(i % 2 == 0 ? int24(400) : int24(-400)));
        }
        _swapTo(Constants.SQRT_PRICE_1_1);
        uint160 sp = oracle.price();
        uint256 navBefore = hook.navAt(pid, sp);
        (uint256 fullRef,,) = _reference(sFull, sp);
        assertEq(navBefore, _navReference(sp), "NAV includes fees");
        assertGt(fullRef, 0);

        uint256 s = _deposit(bob, 100e18, 100e18);
        (uint256 o0, uint256 o1) = _withdraw(bob, s);
        assertLe(PriceMath.value(o0, o1, sp), PriceMath.value(100e18, 100e18, sp) + 1, "no fee capture");
        _assertClaimSolvency();
    }

    function _navReference(uint160 sp) internal view returns (uint256) {
        (uint256 a,,) = _reference(sFull, sp);
        (uint256 b,,) = _reference(sNarrow, sp);
        return a + b + PriceMath.value(hook.poolState(pid).buffer0, hook.poolState(pid).buffer1, sp);
    }

    function _poolPrice() internal view returns (uint160 sp) {
        (sp,,,) = poolManager.getSlot0(pid);
    }
}
