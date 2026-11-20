// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {DarwinTestBase} from "../utils/DarwinTestBase.sol";
import {MockStrategy} from "../utils/mocks/MockStrategy.sol";
import {IDarwinEvents} from "../../src/interfaces/IDarwinEvents.sol";
import {IDarwinTape} from "../../src/interfaces/IDarwinTape.sol";
import {IDarwinStrategy} from "../../src/interfaces/IDarwinStrategy.sol";
import {PriceMath} from "../../src/libraries/PriceMath.sol";
import {VolBand} from "../../src/strategies/VolBand.sol";
import {Sleeve, Phase} from "../../src/types/DarwinTypes.sol";

/// @notice The tape inside the hook: per-block observations from beforeSwap, TWAP/sigma views, the TWAP-vs-oracle
///         gate on deposits and settlement, the afterSwap range sentinel, and keeper nudges.
contract TapeHookTest is DarwinTestBase {
    using StateLibrary for IPoolManager;

    uint256 internal constant T0 = 1_000_000;

    MockStrategy internal passive;
    MockStrategy internal narrow;
    MockStrategy internal wide;
    PoolSwapTest internal swapper;
    uint8 internal sP;
    uint8 internal sN;
    uint8 internal sW;

    function setUp() public override {
        vm.warp(T0);
        super.setUp();
        swapper = new PoolSwapTest(poolManager);
        IERC20(Currency.unwrap(c0)).approve(address(swapper), type(uint256).max);
        IERC20(Currency.unwrap(c1)).approve(address(swapper), type(uint256).max);

        passive = new MockStrategy();
        passive.set(TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 0, 0);
        narrow = new MockStrategy();
        narrow.set(-300, 300, 0, 0);
        wide = new MockStrategy();
        wide.set(-3000, 3000, 0, 0);
        sP = hook.registerGenesisSleeve(key, address(0xA), passive, 0, 0);
        sN = hook.registerGenesisSleeve(key, address(0xB), narrow, 1000, 0);
        sW = hook.registerGenesisSleeve(key, address(0xC), wide, 1000, 0);
        _deposit(alice, 1000e18, 1000e18);
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _genesis() internal {
        hook.settleEpoch(key);
        while (!hook.reallocate(key, 6)) {}
    }

    function _swapTo(int24 tick) internal {
        uint160 target = TickMath.getSqrtPriceAtTick(tick);
        (uint160 cur,,,) = poolManager.getSlot0(pid);
        if (cur == target) return;
        swapper.swap(
            key,
            SwapParams({zeroForOne: target < cur, amountSpecified: -int256(1e30), sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _tick() internal view returns (int24 t) {
        (, t,,) = poolManager.getSlot0(pid);
    }

    /// Sleeve ids announced by `SleeveOutOfRange` in `logs`.
    function _outOfRange(Vm.Log[] memory logs) internal pure returns (uint8[] memory ids) {
        ids = new uint8[](logs.length);
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 3 && logs[i].topics[0] == IDarwinEvents.SleeveOutOfRange.selector) {
                ids[n++] = uint8(uint256(logs[i].topics[2]));
            }
        }
        assembly ("memory-safe") {
            mstore(ids, n)
        }
    }

    function _count(Vm.Log[] memory logs, bytes32 topic0) internal pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == topic0) n++;
        }
    }

    /*//////////////////////////////////////////////////////////////
                              TAPE + VIEWS
    //////////////////////////////////////////////////////////////*/

    function test_tapeSeededAtInitialize() public view {
        assertEq(hook.twapTick(pid, 300), 0);
        assertEq(hook.sigmaTicks(pid, 300), 0);
    }

    /// beforeSwap records the pre-swap tick once per block; the views integrate it exactly.
    function test_twapAndSigmaThroughHook() public {
        _genesis();
        vm.warp(T0 + 100);
        _swapTo(100);
        _swapTo(150); // same block: the tape write is a no-op
        assertEq(_tick(), 150);
        vm.warp(T0 + 200);
        // tick 0 over [T0, T0+100], then 150 over (T0+100, T0+200]
        assertEq(hook.twapTick(pid, 100), 150);
        assertEq(hook.twapTick(pid, 200), 75);
        // one realized move of 150 ticks inside the window
        assertEq(hook.sigmaTicks(pid, 200), 150);
        // the move is older than a 50 s window: no variance in it, TWAP is the live tick
        assertEq(hook.sigmaTicks(pid, 50), 0);
        assertEq(hook.twapTick(pid, 50), 150);
    }

    /*//////////////////////////////////////////////////////////////
                               TWAP GATE
    //////////////////////////////////////////////////////////////*/

    /// The oracle and the pool jump together: spot is in band, but the 5-minute TWAP still says the old price, so a
    /// lagging-oracle deposit is refused until the tape has caught up.
    function test_depositGatedOnTwap() public {
        _genesis();
        vm.warp(T0 + 600);
        uint160 o = TickMath.getSqrtPriceAtTick(100);
        oracle.set(o);
        _swapTo(100);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(PriceMath.PriceDeviation.selector, Constants.SQRT_PRICE_1_1, o));
        hook.deposit(key, 1e18, 1e18, 0, bob);

        vm.warp(T0 + 900);
        assertEq(hook.twapTick(pid, 300), 100);
        _deposit(bob, 1e18, 1e18);
    }

    function test_settleGatedOnTwap() public {
        _genesis();
        vm.warp(T0 + 1 hours);
        uint160 o = TickMath.getSqrtPriceAtTick(100);
        oracle.set(o);
        _swapTo(100);
        vm.expectRevert(abi.encodeWithSelector(PriceMath.PriceDeviation.selector, Constants.SQRT_PRICE_1_1, o));
        hook.settleEpoch(key);
        vm.warp(T0 + 1 hours + 300);
        hook.settleEpoch(key);
        assertEq(uint8(lens.poolState(pid).phase), uint8(Phase.Reallocating));
    }

    /// The spot gate still applies on its own: a pool pushed away from the oracle blocks deposits immediately.
    function test_depositGatedOnSpot() public {
        _genesis();
        vm.warp(T0 + 600);
        _swapTo(100);
        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(
                PriceMath.PriceDeviation.selector, TickMath.getSqrtPriceAtTick(100), Constants.SQRT_PRICE_1_1
            )
        );
        hook.deposit(key, 1e18, 1e18, 0, bob);
    }

    /// Rebalances follow an oracle move at once (spot gate only).
    function test_rebalanceNotGatedOnTwap() public {
        _genesis();
        vm.warp(T0 + 600);
        oracle.set(TickMath.getSqrtPriceAtTick(100));
        _swapTo(100);
        hook.rebalanceSleeve(key, sN);
    }

    /*//////////////////////////////////////////////////////////////
                                SENTINEL
    //////////////////////////////////////////////////////////////*/

    function test_sentinelAnnouncesSleevesThatLeaveRange() public {
        _genesis(); // bracket around tick 0: [-300, 300)

        vm.recordLogs();
        _swapTo(310);
        uint8[] memory ids = _outOfRange(vm.getRecordedLogs());
        assertEq(ids.length, 1, "only narrow left range");
        assertEq(ids[0], sN);

        // inside the new bracket [300, 3000): silent
        vm.recordLogs();
        _swapTo(320);
        assertEq(_outOfRange(vm.getRecordedLogs()).length, 0);

        // back into narrow's range: a crossing, but nobody left range
        vm.recordLogs();
        _swapTo(0);
        assertEq(_outOfRange(vm.getRecordedLogs()).length, 0);

        // up past both narrow (300) and wide (3000)
        vm.recordLogs();
        _swapTo(3010);
        ids = _outOfRange(vm.getRecordedLogs());
        assertEq(ids.length, 2);
        assertEq(ids[0], sN);
        assertEq(ids[1], sW);
    }

    function test_sentinelAnnouncesDownwardExit() public {
        _genesis();
        vm.recordLogs();
        _swapTo(-310);
        uint8[] memory ids = _outOfRange(vm.getRecordedLogs());
        assertEq(ids.length, 1);
        assertEq(ids[0], sN);
    }

    function test_sentinelEventCarriesTick() public {
        _genesis();
        vm.expectEmit(true, true, false, true, address(hook));
        emit IDarwinEvents.SleeveOutOfRange(pid, sN, 310);
        _swapTo(310);
    }

    /// A rebalance re-arms the sentinel around the sleeve's new range.
    function test_rebalanceRearmsSentinel() public {
        _genesis();
        vm.warp(T0 + 600);
        narrow.set(-600, 600, 0, 0);
        hook.rebalanceSleeve(key, sN); // bracket is now [-600, 600)

        vm.recordLogs();
        _swapTo(310);
        assertEq(_outOfRange(vm.getRecordedLogs()).length, 0, "old boundary 300 no longer armed");
        vm.recordLogs();
        _swapTo(610);
        uint8[] memory ids = _outOfRange(vm.getRecordedLogs());
        assertEq(ids.length, 1);
        assertEq(ids[0], sN);
    }

    /*//////////////////////////////////////////////////////////////
                                 NUDGES
    //////////////////////////////////////////////////////////////*/

    /// An overdue epoch is re-announced every 15 minutes until someone settles it, so one failed callback can't
    /// stall the engine.
    function test_epochDueRetriedAfterInterval() public {
        _genesis();
        vm.warp(T0 + 1 hours);
        vm.recordLogs();
        _swapTo(10);
        _swapTo(-10);
        assertEq(_count(vm.getRecordedLogs(), IDarwinEvents.EpochDue.selector), 1);

        vm.warp(T0 + 1 hours + 14 minutes);
        vm.recordLogs();
        _swapTo(10);
        assertEq(_count(vm.getRecordedLogs(), IDarwinEvents.EpochDue.selector), 0, "inside retry interval");

        vm.warp(T0 + 1 hours + 15 minutes);
        vm.expectEmit(true, true, false, false, address(hook));
        emit IDarwinEvents.EpochDue(pid, 1);
        _swapTo(-10);
    }

    /// A stalled reallocation is nudged with its current cursor, which the RSC turns into another batch.
    function test_stalledReallocationNudged() public {
        _genesis();
        vm.warp(T0 + 1 hours);
        hook.settleEpoch(key); // phase Reallocating, nudge clock starts now
        vm.recordLogs();
        _swapTo(10);
        assertEq(_count(vm.getRecordedLogs(), IDarwinEvents.ReallocationStep.selector), 0);

        vm.warp(T0 + 1 hours + 15 minutes);
        vm.expectEmit(true, true, false, true, address(hook));
        emit IDarwinEvents.ReallocationStep(pid, 1, 0, false);
        _swapTo(-10);

        // a batch then moves on, and completion resets the nudge for the next epoch
        assertTrue(hook.reallocate(key, 6));
        assertEq(lens.poolState(pid).nudgedAt, 0);
    }

    /*//////////////////////////////////////////////////////////////
                          STRATEGIES READ THE TAPE
    //////////////////////////////////////////////////////////////*/

    /// VolBand reads `sigmaTicks` from the hook inside the hook's own guarded strategy staticcall. The views carry no
    /// reentrancy lock, so the read succeeds and the band follows realized volatility instead of its fallback.
    function test_volBandReadsHookTapeInsideRebalance() public {
        VolBand vb = new VolBand(IDarwinTape(address(hook)), 600, 200, 120, 6000);
        uint8 sV = hook.registerGenesisSleeve(key, address(0xD), vb, 0, 0);
        _genesis();
        Sleeve memory s = lens.sleeve(pid, sV);
        assertEq(s.pos[0].tickUpper - s.pos[0].tickLower, 6000, "no tape yet: fallback width");

        // one swap per block (explicit clock: the optimizer may fold repeated block.timestamp reads)
        uint256 t = T0;
        for (uint256 i; i < 10; ++i) {
            vm.warp(t += 30);
            _swapTo(i % 2 == 0 ? int24(25) : int24(-25));
        }
        vm.warp(t += 30);
        _swapTo(0);
        vm.warp(t += 5 minutes);

        uint256 sigma = hook.sigmaTicks(pid, 600);
        assertGt(sigma, 0);
        IDarwinStrategy.RangeProposal memory expected = vb.proposeRanges(PoolId.unwrap(pid), 0, 0, 60);
        assertLt(expected.baseUpper - expected.baseLower, 6000, "sigma-driven, not the fallback");

        hook.rebalanceSleeve(key, sV);
        s = lens.sleeve(pid, sV);
        assertEq(s.pos[0].tickLower, expected.baseLower);
        assertEq(s.pos[0].tickUpper, expected.baseUpper);
    }
}
