// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {DarwinTestBase} from "../utils/DarwinTestBase.sol";
import {MockStrategy} from "../utils/mocks/MockStrategy.sol";
import {DarwinState} from "../../src/modules/DarwinState.sol";
import {EpochModule} from "../../src/modules/EpochModule.sol";
import {PriceMath} from "../../src/libraries/PriceMath.sol";
import {IOracleAdapter} from "../../src/interfaces/IOracleAdapter.sol";
import {IDarwinEvents} from "../../src/interfaces/IDarwinEvents.sol";
import {Sleeve, SleeveStatus, Phase} from "../../src/types/DarwinTypes.sol";

/// @notice Epoch lifecycle: settle (score, Hedge weights) and batched claims-only reallocation.
contract EpochTest is DarwinTestBase {
    using StateLibrary for IPoolManager;

    MockStrategy internal passive;
    MockStrategy internal narrow;
    MockStrategy internal wide;
    PoolSwapTest internal swapper;
    uint8 internal sP;
    uint8 internal sN;
    uint8 internal sW;

    function setUp() public override {
        vm.warp(1_000_000);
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
        sP = ext.registerGenesisSleeve(key, address(0xA), passive, 0, 0);
        sN = ext.registerGenesisSleeve(key, address(0xB), narrow, 1000, 0);
        sW = ext.registerGenesisSleeve(key, address(0xC), wide, 1000, 0);
        _deposit(alice, 1000e18, 1000e18);
    }

    function _swapTo(uint160 target) internal {
        (uint160 cur,,,) = poolManager.getSlot0(pid);
        if (cur == target) return;
        swapper.swap(
            key,
            SwapParams({zeroForOne: target < cur, amountSpecified: -int256(1e30), sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// Round trips around the oracle price: fee flow without a net price move.
    function _churn(uint256 rounds) internal {
        for (uint256 i; i < rounds; ++i) {
            _swapTo(TickMath.getSqrtPriceAtTick(i % 2 == 0 ? int24(25) : int24(-25)));
        }
        _swapTo(Constants.SQRT_PRICE_1_1);
    }

    function _pmBal(Currency c) internal view returns (uint256) {
        return IERC20(Currency.unwrap(c)).balanceOf(address(poolManager));
    }

    function _assertClaimsExact() internal view {
        (uint256 l0, uint256 l1) = _ledger();
        assertEq(_claims(c0), l0, "claims0 != ledger0");
        assertEq(_claims(c1), l1, "claims1 != ledger1");
    }

    function _assertMirror() internal view {
        for (uint8 i; i < lens.poolState(pid).sleeveCount; ++i) {
            Sleeve memory s = lens.sleeve(pid, i);
            for (uint256 j; j < s.nPos; ++j) {
                (uint128 l,,) = poolManager.getPositionInfo(
                    pid, address(hook), s.pos[j].tickLower, s.pos[j].tickUpper, bytes32(uint256(i))
                );
                assertEq(l, s.pos[j].liquidity, "INV-2");
            }
        }
    }

    function _sumWeights() internal view returns (uint256 sum) {
        for (uint8 i; i < lens.poolState(pid).sleeveCount; ++i) {
            sum += lens.sleeve(pid, i).weightWad;
        }
    }

    function _settleAndReallocate(uint8 batch) internal returns (uint256 calls) {
        hook.settleEpoch(key);
        bool done;
        while (!done) {
            done = hook.reallocate(key, batch);
            calls++;
        }
    }

    /// D5 exit: the full lifecycle with zero ERC-20 transfers between deposit and withdraw.
    function test_lifecycleIsClaimsOnly() public {
        uint256 pm0 = _pmBal(c0);
        uint256 pm1 = _pmBal(c1);
        vm.recordLogs();
        uint256 g = gasleft();
        hook.settleEpoch(key); // genesis settle: any time
        uint256 gasSettle0 = g - gasleft();
        assertEq(uint8(lens.poolState(pid).phase), uint8(Phase.Reallocating));
        g = gasleft();
        bool done = hook.reallocate(key, 6);
        uint256 gasRealloc = g - gasleft();
        assertTrue(done);
        assertEq(_countErc20Transfers(vm.getRecordedLogs()), 0, "ERC-20 Transfer during settle/reallocate");
        assertEq(_pmBal(c0), pm0, "PM token0 moved");
        assertEq(_pmBal(c1), pm1, "PM token1 moved");

        PoolStateView memory ps = _ps();
        assertEq(ps.epochIndex, 1);
        assertEq(uint8(ps.phase), uint8(Phase.Active));
        // uniform genesis weights: each live sleeve holds about a third of NAV, the buffer about nothing
        uint256 nav = ext.navAt(pid, oracle.price());
        for (uint8 i; i < 3; ++i) {
            (uint256 v,,) = ext.sleeveValueAt(pid, i, oracle.price());
            assertApproxEqRel(v, nav / 3, 0.002e18);
            assertGt(lens.sleeve(pid, i).startValue, 0);
        }
        assertEq(_sumWeights(), 1e18);
        _assertClaimsExact();
        _assertMirror();

        // trade, then a full second epoch, still claims-only
        _churn(10);
        vm.warp(block.timestamp + 1 hours);
        pm0 = _pmBal(c0);
        pm1 = _pmBal(c1);
        vm.recordLogs();
        g = gasleft();
        hook.settleEpoch(key);
        uint256 gasSettle1 = g - gasleft();
        uint256 calls;
        bool d;
        while (!d) {
            d = hook.reallocate(key, 2);
            calls++;
        }
        assertEq(calls, 3, "6 steps in batches of 2");
        assertEq(_countErc20Transfers(vm.getRecordedLogs()), 0, "ERC-20 Transfer in epoch 2");
        assertEq(_pmBal(c0), pm0);
        assertEq(_pmBal(c1), pm1);
        _assertClaimsExact();
        _assertMirror();

        // exits still work and leave the ledger exactly backed
        _withdraw(alice, _shares(alice));
        _assertClaimsExact();
        console2.log("gas settle (genesis, N=3)", gasSettle0);
        console2.log("gas reallocate (6 steps, N=3)", gasRealloc);
        console2.log("gas settle (N=3, with fees)", gasSettle1);
    }

    /// Skill is rewarded: with flow around a stable oracle price, the concentrated sleeve earns more fees per unit
    /// of capital than the passive one, scores a higher excess return, and gains weight.
    function test_betterSleeveGainsWeight() public {
        _settleAndReallocate(6);
        _churn(20);
        vm.warp(block.timestamp + 1 hours);
        hook.settleEpoch(key);
        Sleeve memory p = lens.sleeve(pid, sP);
        Sleeve memory n = lens.sleeve(pid, sN);
        assertGt(n.cumAlphaWad, p.cumAlphaWad, "narrow beats passive on alpha");
        assertGt(n.weightWad, p.weightWad, "capital follows skill");
        assertEq(n.epochsScored, 2);
        assertEq(_sumWeights(), 1e18);
    }

    function test_epochDueEmittedOnceFromAfterSwap() public {
        _settleAndReallocate(6);
        vm.warp(block.timestamp + 1 hours);
        vm.expectEmit(true, true, false, false, address(hook));
        emit IDarwinEvents.EpochDue(pid, 1);
        _swapTo(TickMath.getSqrtPriceAtTick(10));
        assertTrue(_psDue());
        // a second swap in the same epoch does not emit again
        vm.recordLogs();
        _swapTo(TickMath.getSqrtPriceAtTick(-10));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 dues;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == IDarwinEvents.EpochDue.selector) dues++;
        }
        assertEq(dues, 0);
    }

    function test_settleGates() public {
        _settleAndReallocate(6);
        vm.expectRevert(EpochModule.EpochNotOver.selector);
        hook.settleEpoch(key);
        vm.warp(block.timestamp + 1 hours);
        oracle.setFresh(false);
        vm.expectRevert(IOracleAdapter.StaleOracle.selector);
        hook.settleEpoch(key);
        oracle.setFresh(true);
        hook.settleEpoch(key);
        vm.expectRevert(DarwinState.NotActive.selector);
        hook.settleEpoch(key); // single settlement per epoch (INV-9)
    }

    function test_reallocateRequiresReallocatingPhase() public {
        vm.expectRevert(EpochModule.NotReallocating.selector);
        hook.reallocate(key, 6);
    }

    function test_depositsPausedButWithdrawalsOpenDuringReallocation() public {
        hook.settleEpoch(key);
        hook.reallocate(key, 1);
        vm.prank(bob);
        vm.expectRevert(DarwinState.NotActive.selector);
        hook.deposit(key, 1e18, 1e18, 0, bob);
        uint256 half = _shares(alice) / 2;
        (uint256 o0, uint256 o1) = _withdraw(alice, half);
        assertGt(o0 + o1, 0);
        while (!hook.reallocate(key, 1)) {}
        _assertClaimsExact();
    }

    /// A failing strategy cannot block the epoch: its sleeve keeps capital idle and takes a strike.
    function test_failingStrategyCannotBlockReallocation() public {
        _settleAndReallocate(6);
        _churn(20); // the narrow sleeve out-earns the others, so its target rises and it must be re-placed
        vm.warp(block.timestamp + 1 hours);
        narrow.setMode(MockStrategy.Mode.Revert);
        hook.settleEpoch(key);
        while (!hook.reallocate(key, 6)) {}
        Sleeve memory n = lens.sleeve(pid, sN);
        assertGe(n.strikes, 1, "strike recorded");
        assertEq(n.nPos, 0, "no positions placed");
        assertGt(uint256(n.idle0) + n.idle1, 0, "capital kept as idle claims");
        _assertClaimsExact();
    }

    function test_probationSleeveGetsNoCapital() public {
        uint128 stake = uint128(_shares(alice) / 100);
        vm.prank(alice);
        uint8 id = ext.registerSleeve(key, narrow, 500, stake);
        _settleAndReallocate(8);
        Sleeve memory s = lens.sleeve(pid, id);
        assertEq(uint8(s.status), uint8(SleeveStatus.Probation));
        assertEq(s.weightWad, 0);
        // D9: it holds only a dust probe (paper trading), never LP capital
        assertEq(s.nPos, 1);
        assertEq(s.pos[0].liquidity, 1e4);
        (uint256 v,,) = ext.sleeveValueAt(pid, id, oracle.price());
        assertLt(v, 1e6, "probation sleeve holds capital");
    }

    /// INV-3 flavour: reallocation does not destroy value beyond placement rounding.
    function test_reallocationConservesNav() public {
        uint160 sp = oracle.price();
        uint256 before = ext.navAt(pid, sp);
        _settleAndReallocate(6);
        uint256 afterNav = ext.navAt(pid, sp);
        assertLe(afterNav, before);
        assertLe(before - afterNav, 10, "at most a few wei of rounding per position");
    }

    /// INV-5 regression (found by the invariant suite): with the pool off the oracle inside the gate, a same-block
    /// deposit + withdraw used to pocket the concavity gap between the pool-price basket and the oracle-price
    /// basket. Shares are now priced on the payout NAV, so the round trip returns no more than it put in.
    function test_roundTripOffOracleHasNoFreeLunch() public {
        _settleAndReallocate(6);
        oracle.set(TickMath.getSqrtPriceAtTick(-45)); // pool stays at tick 0: 45 bps off, inside the 50 bps gate
        vm.warp(block.timestamp + 10 minutes);
        uint160 p = oracle.price();
        (uint160 sqrtPool,,,) = poolManager.getSlot0(pid);
        // the gap exists: what the vault would pay out is worth more at the oracle than mark-to-oracle NAV says
        assertGt(_payoutAt(sqrtPool, p), ext.navAt(pid, p) + 1e14, "no concavity gap to exploit");

        uint256 in0 = 1000e18;
        uint256 in1 = 1000e18;
        uint256 minted = _deposit(bob, in0, in1);
        (uint256 o0, uint256 o1) = _withdraw(bob, minted);
        assertLe(PriceMath.value(o0, o1, p), PriceMath.value(in0, in1, p), "round trip profited");
        _assertClaimsExact();
    }

    function _payoutAt(uint160 sqrtPool, uint160 p) internal view returns (uint256) {
        uint256 t0 = lens.poolState(pid).buffer0;
        uint256 t1 = lens.poolState(pid).buffer1;
        for (uint8 i; i < lens.poolState(pid).sleeveCount; ++i) {
            (, uint256 s0, uint256 s1) = ext.sleeveValueAt(pid, i, sqrtPool);
            t0 += s0;
            t1 += s1;
        }
        return PriceMath.value(t0, t1, p);
    }

    /// Scores measure curators, not depositor flows: a mid-epoch withdrawal takes the same slice of a sleeve and of its
    /// epoch-start basket, so every sleeve's return is the same as without it.
    function test_withdrawalDoesNotMoveScores() public {
        _settleAndReallocate(6);
        _churn(6);
        vm.warp(1_000_000 + 2 hours);
        uint256 snap = vm.snapshotState();
        int256[] memory base = _settleReturns();
        assertGt(base[1], 0, "no signal to protect");

        vm.revertToState(snap);
        _withdraw(alice, _shares(alice) * 3 / 10);
        int256[] memory flowed = _settleReturns();
        for (uint256 i; i < base.length; ++i) {
            assertApproxEqAbs(flowed[i], base[i], 1e6, "withdrawal moved a score");
        }
        _assertClaimsExact();
    }

    /// Reallocation targets shrink with a withdrawal made between settlement and reallocation.
    function test_withdrawalDuringReallocationScalesTargets() public {
        hook.settleEpoch(key);
        uint128 before = lens.sleeve(pid, sN).targetValue;
        _withdraw(alice, _shares(alice) / 2);
        assertApproxEqRel(lens.sleeve(pid, sN).targetValue, before / 2, 1e6, "target not scaled");
        while (!hook.reallocate(key, 6)) {}
        uint256 nav = ext.navAt(pid, oracle.price());
        for (uint8 i; i < 3; ++i) {
            (uint256 v,,) = ext.sleeveValueAt(pid, i, oracle.price());
            assertApproxEqRel(v, nav / 3, 0.002e18, "later sleeves starved");
        }
    }

    function _settleReturns() internal returns (int256[] memory r) {
        vm.recordLogs();
        hook.settleEpoch(key);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == EpochModule.EpochSettled.selector) {
                (,, r,) = abi.decode(logs[i].data, (uint8[], uint64[], int256[], uint256));
            }
        }
    }

    /// Settlement never runs inside someone else's unlock, where prices and balances are mid-flight.
    function test_settleRefusedInsideAnUnlock() public {
        vm.expectRevert(DarwinState.PoolManagerUnlocked.selector);
        poolManager.unlock("");
    }

    function unlockCallback(bytes calldata) external returns (bytes memory) {
        hook.settleEpoch(key);
        return "";
    }

    /// Settlement leaves fees in the positions; they still count in NAV, and leave with withdrawals.
    function test_uncollectedFeesSurviveSettlement() public {
        _settleAndReallocate(6);
        _churn(8);
        uint160 p = oracle.price();
        uint256 nav = ext.navAt(pid, p);
        vm.warp(1_000_000 + 2 hours);
        hook.settleEpoch(key);
        assertEq(ext.navAt(pid, p), nav, "settlement moved NAV");
        while (!hook.reallocate(key, 6)) {}
        (uint256 o0, uint256 o1) = _withdraw(alice, _shares(alice));
        assertApproxEqRel(PriceMath.value(o0, o1, p), nav, 0.002e18, "fees lost on the way out");
        _assertClaimsExact();
    }

    function test_registerSleeveRequiresStake() public {
        vm.prank(alice);
        vm.expectRevert();
        ext.registerSleeve(key, narrow, 500, 0);
    }

    struct PoolStateView {
        uint32 epochIndex;
        Phase phase;
    }

    function _ps() internal view returns (PoolStateView memory v) {
        v.epochIndex = lens.poolState(pid).epochIndex;
        v.phase = lens.poolState(pid).phase;
    }

    function _psDue() internal view returns (bool) {
        return lens.poolState(pid).nudgedAt != 0;
    }
}
