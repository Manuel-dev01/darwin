// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {DarwinTestBase} from "../utils/DarwinTestBase.sol";
import {MockStrategy} from "../utils/mocks/MockStrategy.sol";
import {DarwinHookHarness} from "../utils/mocks/DarwinHookHarness.sol";
import {DarwinState} from "../../src/modules/DarwinState.sol";
import {IDarwinEvents} from "../../src/interfaces/IDarwinEvents.sol";
import {MarkToOracle} from "../../src/libraries/MarkToOracle.sol";
import {PriceMath} from "../../src/libraries/PriceMath.sol";
import {ProbationLogic} from "../../src/libraries/ProbationLogic.sol";
import {HedgeAllocator} from "../../src/libraries/HedgeAllocator.sol";
import {Sleeve, SleeveStatus, Probe, Phase} from "../../src/types/DarwinTypes.sol";

/// @notice D9 paper-trading probation: dust probes placed in claims at reallocation, virtual mark-to-oracle scoring
///         from real fee growth, promotion against the passive expert, retirement on strikes or expiry.
contract ProbationTest is DarwinTestBase {
    using StateLibrary for IPoolManager;

    PoolSwapTest internal swapper;
    DarwinHookHarness internal h;
    MockStrategy internal passive;
    MockStrategy internal wide;
    MockStrategy internal probeStrat;
    uint8 internal constant SP = 0;
    uint8 internal constant SW = 1;
    uint8 internal constant SPROBE = 2;
    uint256 internal clock = 1_000_000;

    function _hookArtifact() internal pure override returns (string memory) {
        return "DarwinHookHarness.sol:DarwinHookHarness";
    }

    function setUp() public override {
        vm.warp(clock);
        super.setUp();
        h = DarwinHookHarness(address(hook));
        swapper = new PoolSwapTest(poolManager);
        IERC20(Currency.unwrap(c0)).approve(address(swapper), type(uint256).max);
        IERC20(Currency.unwrap(c1)).approve(address(swapper), type(uint256).max);

        passive = new MockStrategy();
        passive.set(TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 0, 0);
        wide = new MockStrategy();
        wide.set(-3000, 3000, 0, 0);
        probeStrat = new MockStrategy();
        probeStrat.set(-240, 240, 0, 0);

        ext.registerGenesisSleeve(key, address(0xA), passive, 0, 0);
        ext.registerGenesisSleeve(key, address(0xB), wide, 0, 0);
        _deposit(alice, 1000e18, 1000e18);
        _deposit(bob, 10e18, 10e18);
        uint128 stake = uint128(_shares(bob) / 2); // before the prank: a call in the arguments would consume it
        vm.prank(bob);
        ext.registerSleeve(key, probeStrat, 1000, stake);
        hook.settleEpoch(key); // genesis
        while (!hook.reallocate(key, 6)) {}
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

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

    /// Fixed-size exact-in round trips (fixed volume, so extra liquidity dilutes fee growth).
    function _swapExact(bool zeroForOne, uint256 amountIn) internal {
        swapper.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// Mean-reverting flow around the oracle: fees without a net price move.
    function _churn(uint256 rounds) internal {
        for (uint256 i; i < rounds; ++i) {
            _swapTo(TickMath.getSqrtPriceAtTick(i % 2 == 0 ? int24(120) : int24(-120)));
        }
        _swapTo(TickMath.getSqrtPriceAtTick(0));
    }

    /// One epoch: churn, wait out the epoch (plus a TWAP window), settle, reallocate to done.
    function _epoch(uint256 rounds) internal {
        _churn(rounds);
        uint256 endsAt = lens.poolState(pid).endsAt;
        if (clock < endsAt) clock = endsAt;
        clock += 6 minutes;
        vm.warp(clock);
        hook.settleEpoch(key);
        while (!hook.reallocate(key, 6)) {}
    }

    function _probeValue() internal view returns (uint256 v) {
        (v,,) = ext.sleeveValueAt(pid, SPROBE, oracle.price());
    }

    /*//////////////////////////////////////////////////////////////
                               PLACEMENT
    //////////////////////////////////////////////////////////////*/

    function test_probePlacedAtGenesisReallocation() public view {
        Sleeve memory s = lens.sleeve(pid, SPROBE);
        Probe memory pr = lens.probe(pid, SPROBE);
        assertEq(uint8(s.status), uint8(SleeveStatus.Probation));
        assertEq(s.nPos, 1);
        assertEq(s.pos[0].tickLower, -240);
        assertEq(s.pos[0].tickUpper, 240);
        assertEq(s.pos[0].liquidity, ProbationLogic.PROBE_LIQUIDITY);
        (uint128 l,,) = poolManager.getPositionInfo(pid, address(hook), -240, 240, bytes32(uint256(SPROBE)));
        assertEq(l, ProbationLogic.PROBE_LIQUIDITY, "probe is a real position at the sleeve's salt");
        // virtual size: 0.5% of the active liquidity at placement
        assertApproxEqRel(pr.virtualL, poolManager.getLiquidity(pid) / 200, 0.001e18);
        assertGt(pr.startValue, 0);
        (uint256 g0, uint256 g1) = poolManager.getFeeGrowthInside(pid, -240, 240);
        assertEq(pr.fg0Start, g0);
        assertEq(pr.fg1Start, g1);
    }

    /// Probation sleeves hold no LP capital: a probe is dust, and its weight and target stay zero.
    function test_probationHoldsOnlyDust() public {
        assertLt(_probeValue(), 1e6, "probe is not dust");
        assertEq(lens.sleeve(pid, SPROBE).weightWad, 0);
        assertEq(lens.sleeve(pid, SPROBE).targetValue, 0);
        _epoch(10);
        assertLt(_probeValue(), 1e6, "probe is not dust after an epoch");
        assertEq(lens.sleeve(pid, SPROBE).weightWad, 0);
        _assertClaimsExact();
    }

    /// The probe follows its strategy: re-placed at the current proposal each epoch.
    function test_probeFollowsStrategyEachEpoch() public {
        probeStrat.set(-600, 600, 0, 0);
        _epoch(4);
        Sleeve memory s = lens.sleeve(pid, SPROBE);
        assertEq(s.pos[0].tickLower, -600);
        assertEq(s.pos[0].tickUpper, 600);
        (uint128 old,,) = poolManager.getPositionInfo(pid, address(hook), -240, 240, bytes32(uint256(SPROBE)));
        assertEq(old, 0, "old probe left in place");
    }

    /*//////////////////////////////////////////////////////////////
                                SCORING
    //////////////////////////////////////////////////////////////*/

    /// The emitted virtual return equals an independent recomputation from PoolManager state.
    function test_virtualScoreMatchesIndependentMath() public {
        _churn(10);
        uint256 endsAt = lens.poolState(pid).endsAt;
        clock = endsAt + 6 minutes;
        vm.warp(clock);

        Probe memory pr = lens.probe(pid, SPROBE);
        Sleeve memory s = lens.sleeve(pid, SPROBE);
        uint160 p = oracle.price();
        (uint256 g0, uint256 g1) = poolManager.getFeeGrowthInside(pid, s.pos[0].tickLower, s.pos[0].tickUpper);
        uint256 f0;
        uint256 f1;
        unchecked {
            f0 = FullMath.mulDiv(pr.virtualL, g0 - pr.fg0Start, FixedPoint128.Q128);
            f1 = FullMath.mulDiv(pr.virtualL, g1 - pr.fg1Start, FixedPoint128.Q128);
        }
        assertGt(f0 + f1, 0, "no virtual fees earned");
        (uint256 a0, uint256 a1) = MarkToOracle.amountsAt(p, s.pos[0].tickLower, s.pos[0].tickUpper, pr.virtualL);
        int256 v1 = int256(PriceMath.value(a0 + f0, a1 + f1, p));
        int256 h1 = int256(PriceMath.value(pr.hodl0, pr.hodl1, p));
        int256 expected = (v1 - h1) * 1e18 / int256(uint256(pr.startValue));

        vm.recordLogs();
        hook.settleEpoch(key);
        (int256 r, int256 cumV,, uint16 epochs) = _scored(vm.getRecordedLogs(), SPROBE);
        assertEq(r, expected, "virtual return");
        assertGt(r, 0, "a concentrated probe in mean-reverting flow earns");
        assertEq(epochs, 1);
        assertEq(cumV, HedgeAllocator.scaledReward(expected, lens.poolConfig(pid).rhoBps), "clipped reward sum");
        assertEq(lens.probe(pid, SPROBE).virtualL, 0, "virtual position closes at settlement");
    }

    function _scored(Vm.Log[] memory logs, uint8 sleeveId)
        internal
        pure
        returns (int256 r, int256 cumV, int256 cumP, uint16 epochs)
    {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IDarwinEvents.ProbationScored.selector && uint256(logs[i].topics[2]) == sleeveId) {
                (r, cumV, cumP, epochs) = abi.decode(logs[i].data, (int256, int256, int256, uint16));
                return (r, cumV, cumP, epochs);
            }
        }
        revert("no ProbationScored");
    }

    /// D9 exit criterion: the probe's virtual fees are within 1% of what an equal-size real position earns over the
    /// same flow. The only gap is self-dilution (the virtual liquidity does not dilute the fee growth it earns).
    function test_probeAccuracyVsEqualRealPosition() public {
        Probe memory pr = lens.probe(pid, SPROBE);
        uint128 vL = pr.virtualL;
        // fund the counterfactual's capital in the buffer in both branches, so the branches differ only by the position
        _deposit(alice, 100e18, 100e18);
        uint256 snap = vm.snapshotState();

        // A: the virtual probe alone
        for (uint256 i; i < 8; ++i) {
            _swapExact(i % 2 == 0, 3e18);
        }
        (uint256 g0, uint256 g1) = poolManager.getFeeGrowthInside(pid, -240, 240);
        uint256 virtualFees;
        unchecked {
            virtualFees = FullMath.mulDiv(vL, (g0 - pr.fg0Start) + (g1 - pr.fg1Start), FixedPoint128.Q128);
        }

        // B: the same flow against a real position of the same size and range
        vm.revertToState(snap);
        MockStrategy same = new MockStrategy();
        same.set(-240, 240, 0, 0);
        uint32 epoch = lens.poolState(pid).epochIndex;
        h.harnessSetEpoch(key, 0);
        uint8 real = ext.registerGenesisSleeve(key, address(0xD), same, 0, 0);
        h.harnessSetEpoch(key, epoch);
        (uint160 sqrtPool,,,) = poolManager.getSlot0(pid);
        (uint256 n0, uint256 n1) = MarkToOracle.amountsAt(sqrtPool, -240, 240, vL);
        h.harnessFundSleeve(key, real, uint128(n0 + 2), uint128(n1 + 2));
        hook.rebalanceSleeve(key, real);
        uint128 lReal = lens.sleeve(pid, real).pos[0].liquidity;
        assertApproxEqRel(lReal, vL, 0.0001e18, "counterfactual size");
        (, uint256 last0, uint256 last1) =
            poolManager.getPositionInfo(pid, address(hook), -240, 240, bytes32(uint256(real)));
        for (uint256 i; i < 8; ++i) {
            _swapExact(i % 2 == 0, 3e18);
        }
        (g0, g1) = poolManager.getFeeGrowthInside(pid, -240, 240);
        uint256 realFees;
        unchecked {
            realFees = FullMath.mulDiv(vL, (g0 - last0) + (g1 - last1), FixedPoint128.Q128);
        }
        // per unit of liquidity, scaled to vL in both cases
        assertGt(realFees, 0);
        assertGe(virtualFees, realFees, "virtual should overestimate (no self-dilution)");
        uint256 err = (virtualFees - realFees) * 1e18 / realFees;
        emit log_named_decimal_uint("probe virtual-fee error vs equal real position (%)", err * 100, 18);
        assertLe(err, 0.01e18, "probe error above 1%");
    }

    /*//////////////////////////////////////////////////////////////
                         PROMOTION / RETIREMENT
    //////////////////////////////////////////////////////////////*/

    /// A probe that beats the passive expert (after the haircut) for probationEpochs is promoted, joins the live set at
    /// the floor share, and receives real capital at that same reallocation.
    function test_outperformingProbeIsPromoted() public {
        uint16 need = lens.poolConfig(pid).probationEpochs;
        for (uint256 e = 1; e < need; ++e) {
            _epoch(6);
            assertEq(uint8(lens.sleeve(pid, SPROBE).status), uint8(SleeveStatus.Probation), "promoted early");
        }
        _churn(6);
        clock = uint256(lens.poolState(pid).endsAt) + 6 minutes;
        vm.warp(clock);
        vm.expectEmit(true, true, true, false, address(hook));
        emit IDarwinEvents.SleevePromoted(pid, SPROBE, lens.poolState(pid).epochIndex);
        hook.settleEpoch(key);
        assertEq(uint8(lens.sleeve(pid, SPROBE).status), uint8(SleeveStatus.Live));
        assertEq(lens.poolState(pid).probationCount, 0);
        assertEq(lens.poolState(pid).liveCount, 3);
        uint256 floorShare = uint256(lens.poolConfig(pid).floorBps) * 1e14 / 3;
        assertGe(lens.sleeve(pid, SPROBE).weightWad, floorShare - 1, "promoted sleeve starts at the floor share");

        while (!hook.reallocate(key, 6)) {}
        uint256 nav = ext.navAt(pid, oracle.price());
        assertApproxEqRel(_probeValue(), nav * lens.sleeve(pid, SPROBE).weightWad / 1e18, 0.01e18, "not funded");
        assertEq(lens.sleeve(pid, SPROBE).pos[0].tickLower, -240, "re-placed at its strategy's range");
        _assertClaimsExact();
    }

    /// No edge over passive (a still market: both earn nothing): never promoted, retired at 2 x probationEpochs.
    function test_probeWithoutEdgeRetiresAtExpiry() public {
        uint16 need = lens.poolConfig(pid).probationEpochs;
        for (uint256 e = 1; e < uint256(need) * 2; ++e) {
            _epoch(0);
            assertEq(uint8(lens.sleeve(pid, SPROBE).status), uint8(SleeveStatus.Probation));
        }
        assertEq(lens.probe(pid, SPROBE).epochs, uint256(need) * 2 - 1, "an epoch went unscored");
        clock = uint256(lens.poolState(pid).endsAt) + 6 minutes;
        vm.warp(clock);
        vm.expectEmit(true, true, true, true, address(hook));
        emit IDarwinEvents.SleeveRetired(pid, SPROBE, lens.poolState(pid).epochIndex, 2);
        hook.settleEpoch(key);
        while (!hook.reallocate(key, 6)) {}
        assertEq(uint8(lens.sleeve(pid, SPROBE).status), uint8(SleeveStatus.Retired));
        assertEq(lens.poolState(pid).probationCount, 0);
        assertEq(lens.sleeve(pid, SPROBE).nPos, 0, "probe not removed");
        assertEq(_probeValue(), 0, "dust not returned to the buffer");
        _assertClaimsExact();
    }

    /// A probe strategy that keeps failing takes a strike per placement and is retired at three, freeing its slot.
    function test_failingProbeStrikesOut() public {
        probeStrat.setMode(MockStrategy.Mode.Revert);
        _epoch(2); // strike 1 at this reallocation
        _epoch(2); // 2
        _epoch(2); // 3
        assertEq(lens.sleeve(pid, SPROBE).strikes, 3);
        vm.recordLogs();
        _epoch(2); // retired at settlement
        assertEq(uint8(lens.sleeve(pid, SPROBE).status), uint8(SleeveStatus.Retired));
        assertEq(lens.poolState(pid).probationCount, 0);
        // the slot is free again
        uint128 st = uint128(_shares(bob));
        vm.prank(bob);
        assertEq(ext.registerSleeve(key, wide, 0, st), SPROBE, "retired slot reused");
        assertEq(lens.poolState(pid).probationCount, 1);
    }

    /// A probe with a strike is never promoted, however well it scores.
    function test_strikeBlocksPromotion() public {
        h.harnessSetStrikes(key, SPROBE, 1);
        uint16 need = lens.poolConfig(pid).probationEpochs;
        for (uint256 e; e < need + 2; ++e) {
            _epoch(6);
        }
        assertEq(uint8(lens.sleeve(pid, SPROBE).status), uint8(SleeveStatus.Probation));
        assertGt(lens.probe(pid, SPROBE).cumVirtualWad, lens.probe(pid, SPROBE).cumPassiveWad, "it did outscore");
    }

    /// Three strikes retire a live sleeve (its capital returns to the buffer); the passive expert is never retired.
    function test_threeStrikesRetireLiveSleeveButNotPassive() public {
        h.harnessSetStrikes(key, SW, 3);
        h.harnessSetStrikes(key, SP, 3);
        _epoch(2);
        assertEq(uint8(lens.sleeve(pid, SW).status), uint8(SleeveStatus.Retired));
        assertEq(uint8(lens.sleeve(pid, SP).status), uint8(SleeveStatus.Live), "passive expert retired");
        assertEq(lens.poolState(pid).liveCount, 1);
        (uint256 v,,) = ext.sleeveValueAt(pid, SW, oracle.price());
        assertEq(v, 0, "retired sleeve kept capital");
        assertEq(lens.sleeve(pid, SP).weightWad, 1e18);
        _assertClaimsExact();
    }

    /// Withdrawals take a pro-rata slice of the probe too, but never its last unit: ticks stay initialized.
    function test_fullExitNeverEmptiesTheProbe() public {
        _withdraw(alice, _shares(alice));
        _withdraw(bob, _shares(bob));
        assertGt(lens.sleeve(pid, SPROBE).pos[0].liquidity, 0);
        _assertClaimsExact();
    }

    /// The registry is capped at 32 sleeves (reallocation walks 2 steps per sleeve on a uint8 cursor).
    function test_registrationCappedAt32Sleeves() public {
        h.harnessSetSleeveCount(key, 31);
        uint128 st = uint128(_shares(bob) / 2);
        vm.prank(bob);
        ext.registerSleeve(key, wide, 0, st); // the 32nd
        assertEq(lens.poolState(pid).sleeveCount, 32);
        vm.prank(bob);
        vm.expectRevert(DarwinState.TooManySleeves.selector);
        ext.registerSleeve(key, wide, 0, st);
    }

    function _assertClaimsExact() internal view {
        (uint256 l0, uint256 l1) = _ledger();
        assertEq(_claims(c0), l0, "claims0 != ledger0");
        assertEq(_claims(c1), l1, "claims1 != ledger1");
    }
}
