// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {DarwinTestBase} from "../utils/DarwinTestBase.sol";
import {MockStrategy} from "../utils/mocks/MockStrategy.sol";
import {DarwinHookHarness} from "../utils/mocks/DarwinHookHarness.sol";
import {DarwinState} from "../../src/modules/DarwinState.sol";
import {SleeveLogic} from "../../src/libraries/SleeveLogic.sol";
import {MarkToOracle} from "../../src/libraries/MarkToOracle.sol";
import {PriceMath} from "../../src/libraries/PriceMath.sol";
import {PoolConfig, Sleeve} from "../../src/types/DarwinTypes.sol";

/// @dev Exposes the internal range helper to the fuzzer.
contract RemainderRangeHarness {
    function range(uint256 idle0, uint256 idle1, uint160 sqrtPool, int24 ts, int24 width)
        external
        pure
        returns (int24, int24)
    {
        return SleeveLogic.remainderRange(idle0, idle1, sqrtPool, ts, width);
    }
}

/// @notice The remainder range: a free limit slot takes the leftover the base could not use, one-sided next to the
///         pool price, instead of leaving it idle.
contract RemainderTest is DarwinTestBase {
    using StateLibrary for IPoolManager;

    int24 internal constant WIDTH = 600;

    MockStrategy internal strat;
    DarwinHookHarness internal h;

    function _hookArtifact() internal pure override returns (string memory) {
        return "DarwinHookHarness.sol:DarwinHookHarness";
    }

    function _poolConfig() internal view override returns (PoolConfig memory c) {
        c = defaultConfig(oracle);
        c.remainderWidth = WIDTH;
    }

    function setUp() public override {
        vm.warp(1_000_000);
        super.setUp();
        h = DarwinHookHarness(address(hook));
        strat = new MockStrategy();
        strat.set(-600, 600, 0, 0);
        _deposit(alice, 1000e18, 1000e18);
    }

    function _sleeve(uint128 a0, uint128 a1) internal returns (uint8 id) {
        id = ext.registerGenesisSleeve(key, address(0xC0FFEE), strat, 1000, 0);
        h.harnessFundSleeve(key, id, a0, a1);
    }

    function _swap(bool zeroForOne, uint256 amountIn) internal {
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: zeroForOne,
            poolKey: key,
            hookData: "",
            receiver: address(this),
            deadline: block.timestamp + 1
        });
    }

    function _assertMirror(uint8 sid) internal view {
        Sleeve memory s = lens.sleeve(pid, sid);
        for (uint256 j; j < s.nPos; ++j) {
            (uint128 l,,) = poolManager.getPositionInfo(
                pid, address(hook), s.pos[j].tickLower, s.pos[j].tickUpper, bytes32(uint256(sid))
            );
            assertEq(l, s.pos[j].liquidity, "INV-2 mirror");
        }
    }

    function _assertClaimsExact() internal view {
        (uint256 l0, uint256 l1) = _ledger();
        assertEq(_claims(c0), l0, "claims0 != ledger0");
        assertEq(_claims(c1), l1, "claims1 != ledger1");
    }

    function _value(Sleeve memory s, uint160 sq) internal pure returns (uint256) {
        uint256 a0 = s.idle0;
        uint256 a1 = s.idle1;
        for (uint256 j; j < s.nPos; ++j) {
            (uint256 p0, uint256 p1) =
                MarkToOracle.amountsAt(sq, s.pos[j].tickLower, s.pos[j].tickUpper, s.pos[j].liquidity);
            a0 += p0;
            a1 += p1;
        }
        return PriceMath.value(a0, a1, sq);
    }

    /// Surplus token0 goes into [one spacing above the price, + width]: token0 only, nothing material left idle.
    function test_surplusToken0PlacedAbovePrice() public {
        uint8 id = _sleeve(100e18, 40e18);
        uint160 sq = TickMath.getSqrtPriceAtTick(0);
        uint256 before = PriceMath.value(100e18, 40e18, sq);
        hook.rebalanceSleeve(key, id);

        Sleeve memory s = lens.sleeve(pid, id);
        assertEq(s.nPos, 2);
        assertEq(s.pos[1].tickLower, 60);
        assertEq(s.pos[1].tickUpper, 60 + WIDTH);
        assertGt(s.pos[1].liquidity, 0);
        assertLt(s.idle0, 1e6, "token0 surplus left idle");
        assertLt(s.idle1, 1e6, "base did not use token1");
        assertGe(_value(s, sq) + 10, before, "value lost beyond rounding");
        _assertMirror(id);
        _assertClaimsExact();
    }

    /// Surplus token1 goes into [floor - width, floor]: token1 only.
    function test_surplusToken1PlacedBelowPrice() public {
        uint8 id = _sleeve(40e18, 100e18);
        hook.rebalanceSleeve(key, id);

        Sleeve memory s = lens.sleeve(pid, id);
        assertEq(s.nPos, 2);
        assertEq(s.pos[1].tickLower, -WIDTH);
        assertEq(s.pos[1].tickUpper, 0);
        assertLt(s.idle0, 1e6);
        assertLt(s.idle1, 1e6, "token1 surplus left idle");
        _assertMirror(id);
        _assertClaimsExact();
    }

    /// The pool price, not the oracle, decides the side and the edge: off a spacing boundary, at a negative tick.
    function test_rangeFollowsPoolTick() public {
        MockStrategy full = new MockStrategy();
        full.set(TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 0, 0);
        uint8 lp = ext.registerGenesisSleeve(key, address(0xBEEF), full, 1000, 0);
        h.harnessFundSleeve(key, lp, 400e18, 400e18);
        hook.rebalanceSleeve(key, lp);
        _swap(true, 5e18); // push the price down, off a spacing boundary
        (, int24 tick,,) = poolManager.getSlot0(pid);
        assertLt(tick, 0);
        (uint160 sqrtPool,,,) = poolManager.getSlot0(pid);
        oracle.set(sqrtPool);
        uint8 id = _sleeve(100e18, 40e18);
        hook.rebalanceSleeve(key, id);

        Sleeve memory s = lens.sleeve(pid, id);
        int24 floored = tick / 60;
        if (tick % 60 != 0) floored--;
        floored *= 60;
        assertEq(s.nPos, 2);
        assertEq(s.pos[1].tickLower, floored + 60);
        assertEq(s.pos[1].tickUpper, floored + 60 + WIDTH);
        _assertMirror(id);
        _assertClaimsExact();
    }

    /// A strategy's own limit always wins; the remainder range only fills an unused slot.
    function test_strategyLimitTakesPrecedence() public {
        strat.set(-600, 600, -660, -60); // token1 limit while the surplus is token0
        uint8 id = _sleeve(100e18, 40e18);
        hook.rebalanceSleeve(key, id);

        Sleeve memory s = lens.sleeve(pid, id);
        assertGt(s.idle0, 50e18, "surplus stays idle under the curator's own limit");
        for (uint256 j = 1; j < s.nPos; ++j) {
            assertEq(s.pos[j].tickLower, -660, "not the curator's limit");
        }
    }

    /// The passive benchmark stays passive: a full-range base gets no remainder range.
    function test_fullRangeBaseHasNoRemainder() public {
        strat.set(TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 0, 0);
        uint8 id = _sleeve(100e18, 40e18);
        hook.rebalanceSleeve(key, id);

        Sleeve memory s = lens.sleeve(pid, id);
        assertEq(s.nPos, 1);
        assertGt(s.idle0, 50e18);
    }

    /// No leftover (balanced funding): no dust position is opened.
    function test_noLeftoverNoRange() public {
        uint8 id = _sleeve(0, 0);
        hook.rebalanceSleeve(key, id);
        assertEq(lens.sleeve(pid, id).nPos, 0);
    }

    /// Claims-only: no ERC-20 moves, and the PoolManager's balances are unchanged.
    function test_remainderIsClaimsOnly() public {
        uint8 id = _sleeve(100e18, 40e18);
        uint256 pm0 = IERC20(Currency.unwrap(c0)).balanceOf(address(poolManager));
        uint256 pm1 = IERC20(Currency.unwrap(c1)).balanceOf(address(poolManager));
        vm.recordLogs();
        hook.rebalanceSleeve(key, id);
        assertEq(_countErc20Transfers(vm.getRecordedLogs()), 0);
        assertEq(IERC20(Currency.unwrap(c0)).balanceOf(address(poolManager)), pm0);
        assertEq(IERC20(Currency.unwrap(c1)).balanceOf(address(poolManager)), pm1);
    }

    /// The point of it: when the price comes back up through the range, the surplus token0 is sold for token1.
    function test_surplusConvertsWhenPriceReturns() public {
        uint8 id = _sleeve(100e18, 40e18);
        hook.rebalanceSleeve(key, id);
        _swap(false, 30e18); // price up into the remainder range

        Sleeve memory s = lens.sleeve(pid, id);
        (uint160 sqrtPool,,,) = poolManager.getSlot0(pid);
        (uint256 r0, uint256 r1) =
            MarkToOracle.amountsAt(sqrtPool, s.pos[1].tickLower, s.pos[1].tickUpper, s.pos[1].liquidity);
        (, int24 tick,,) = poolManager.getSlot0(pid);
        assertGt(tick, 60, "price did not reach the range");
        assertGt(r1, 0, "no token1 from the remainder");
        assertLt(r0, 60e18, "remainder kept all its token0");
    }

    /// Withdrawal slices the remainder range like any other position and the vault stays solvent.
    function test_withdrawAfterRemainder() public {
        uint8 id = _sleeve(100e18, 40e18);
        hook.rebalanceSleeve(key, id);
        _swap(false, 20e18);
        _swap(true, 20e18);
        uint256 sh = _shares(alice);
        vm.prank(alice);
        hook.withdraw(key, sh / 2, 0, 0, alice);
        _assertMirror(id);
        _assertClaimsExact();
    }

    function test_configRejectsBadRemainderWidth() public {
        PoolKey memory k2 = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        int24[4] memory bad = [int24(-60), int24(65), int24(20), int24(20_010)]; // negative, misaligned, < min, > max
        for (uint256 i; i < bad.length; ++i) {
            PoolConfig memory cfg = defaultConfig(oracle);
            cfg.remainderWidth = bad[i];
            vm.expectRevert(DarwinState.InvalidConfig.selector);
            ext.configurePool(k2, cfg);
        }
        PoolConfig memory ok = defaultConfig(oracle);
        ok.remainderWidth = 600;
        ext.configurePool(k2, ok);
    }

    /// The range is aligned, `width` wide, inside the usable ticks, and one-sided at the pool price on the side of
    /// the larger leftover; or empty.
    function testFuzz_rangeIsOneSided(uint128 idle0, uint128 idle1, uint160 sqrtPool, uint8 tsSel, uint16 k) public {
        RemainderRangeHarness rh = new RemainderRangeHarness();
        sqrtPool = uint160(bound(sqrtPool, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));
        int24 ts = [int24(1), int24(10), int24(60), int24(200)][tsSel % 4];
        int24 width = ts * int24(uint24(bound(k, 1, 20_000 / uint256(uint24(ts)))));
        (int24 lo, int24 hi) = rh.range(idle0, idle1, sqrtPool, ts, width);
        if (lo == hi) return;
        assertEq(hi - lo, width);
        assertEq(lo % ts, 0);
        assertEq(hi % ts, 0);
        assertGe(lo, TickMath.minUsableTick(ts));
        assertLe(hi, TickMath.maxUsableTick(ts));
        if (PriceMath.token0InToken1(idle0, sqrtPool) >= idle1) {
            assertLt(sqrtPool, TickMath.getSqrtPriceAtTick(lo), "token0 range not above the price");
        } else {
            assertGe(sqrtPool, TickMath.getSqrtPriceAtTick(hi), "token1 range not below the price");
        }
    }
}

/// @notice With the remainder off (width 0), behaviour is as before: the leftover stays idle.
contract RemainderOffTest is DarwinTestBase {
    function _hookArtifact() internal pure override returns (string memory) {
        return "DarwinHookHarness.sol:DarwinHookHarness";
    }

    function setUp() public override {
        vm.warp(1_000_000);
        super.setUp();
        _deposit(alice, 1000e18, 1000e18);
    }

    function test_offLeavesLeftoverIdle() public {
        MockStrategy strat = new MockStrategy();
        strat.set(-600, 600, 0, 0);
        uint8 id = ext.registerGenesisSleeve(key, address(0xC0FFEE), strat, 1000, 0);
        DarwinHookHarness(address(hook)).harnessFundSleeve(key, id, 100e18, 40e18);
        hook.rebalanceSleeve(key, id);
        Sleeve memory s = lens.sleeve(pid, id);
        assertEq(s.nPos, 1);
        assertGt(s.idle0, 50e18);
    }
}
