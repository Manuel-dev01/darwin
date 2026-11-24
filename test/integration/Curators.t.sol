// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {DarwinTestBase} from "../utils/DarwinTestBase.sol";
import {MockStrategy} from "../utils/mocks/MockStrategy.sol";
import {DarwinHookHarness} from "../utils/mocks/DarwinHookHarness.sol";
import {DarwinState} from "../../src/modules/DarwinState.sol";
import {IDarwinEvents} from "../../src/interfaces/IDarwinEvents.sol";
import {Sleeve, SleeveStatus} from "../../src/types/DarwinTypes.sol";

/// @notice D10 curator economics through the real hook: performance fees in escrow, clawback, stake and exit timelock,
///         slot reuse, and the fee vote.
contract CuratorsTest is DarwinTestBase {
    using StateLibrary for IPoolManager;

    PoolSwapTest internal swapper;
    DarwinHookHarness internal h;
    MockStrategy internal passive;
    MockStrategy internal narrow;
    MockStrategy internal wide;
    address internal curN = makeAddr("curatorNarrow");
    address internal curW = makeAddr("curatorWide");
    uint8 internal constant SN = 1;
    uint8 internal constant SW = 2;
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
        narrow = new MockStrategy();
        narrow.set(-300, 300, 0, 0);
        wide = new MockStrategy();
        wide.set(-3000, 3000, 0, 0);
        ext.registerGenesisSleeve(key, address(0xA), passive, 0, 0);
        ext.registerGenesisSleeve(key, curN, narrow, 1000, 0);
        ext.registerGenesisSleeve(key, curW, wide, 1000, 0);
        _deposit(alice, 1000e18, 1000e18);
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

    function _settle() internal {
        uint256 endsAt = lens.poolState(pid).endsAt;
        if (clock < endsAt) clock = endsAt;
        clock += 6 minutes;
        vm.warp(clock);
        hook.settleEpoch(key);
    }

    /// `rounds` of mean-reverting flow around tick 0, then settle and reallocate.
    function _epoch(uint256 rounds) internal {
        for (uint256 i; i < rounds; ++i) {
            _swapTo(i % 2 == 0 ? int24(100) : int24(-100));
        }
        _swapTo(0);
        _settle();
        while (!hook.reallocate(key, 6)) {}
    }

    /// A trending epoch: the market moves to `tick` and stays there, so concentrated liquidity trails HODL.
    function _trend(int24 tick) internal {
        oracle.set(TickMath.getSqrtPriceAtTick(tick));
        _swapTo(tick);
        _settle();
    }

    /// Custody: the hook's own share balance is exactly the stakes, escrows and exit claims it owes.
    function _assertCustody(uint256 exitShares) internal view {
        uint256 owed = exitShares;
        for (uint8 i; i < lens.poolState(pid).sleeveCount; ++i) {
            Sleeve memory s = lens.sleeve(pid, i);
            owed += uint256(s.stakeShares) + s.escrowUnvested + s.escrowVested;
        }
        assertEq(hook.balanceOf(address(hook), hook.shareId(pid)), owed, "share custody");
    }

    /*//////////////////////////////////////////////////////////////
                              PERFORMANCE FEE
    //////////////////////////////////////////////////////////////*/

    function test_alphaAccruesEscrowInSharesNotTokens() public {
        uint256 supply = lens.poolState(pid).totalShares;
        _epoch(10);
        Sleeve memory s = lens.sleeve(pid, SN);
        assertGt(s.cumAlphaWad, 0, "narrow should beat HODL in mean-reverting flow");
        assertGt(s.escrowUnvested, 0, "no fee accrued");
        assertEq(lens.sleeve(pid, 0).escrowUnvested, 0, "passive charges nothing");
        assertEq(
            lens.poolState(pid).totalShares,
            supply + s.escrowUnvested + lens.sleeve(pid, SW).escrowUnvested,
            "supply grew by exactly the fees"
        );
        _assertClaimsExact(); // fees are shares: no claim balance was paid out
        _assertCustody(0);
    }

    /// The fee dilutes depositors by at most perfFeeBps of the alpha.
    function test_feeCostsDepositorsAtMostTheirRate() public {
        for (uint256 i; i < 10; ++i) {
            _swapTo(i % 2 == 0 ? int24(100) : int24(-100));
        }
        _swapTo(0);
        clock = uint256(lens.poolState(pid).endsAt) + 6 minutes;
        vm.warp(clock);
        uint256 nav = ext.navAt(pid, oracle.price());
        Sleeve memory a = lens.sleeve(pid, SN);
        Sleeve memory b = lens.sleeve(pid, SW);
        (uint256 va,,) = ext.sleeveValueAt(pid, SN, oracle.price());
        (uint256 vb,,) = ext.sleeveValueAt(pid, SW, oracle.price());
        uint256 alpha = (va - a.startValue) + (vb - b.startValue); // oracle unchanged, so H1 == V0
        hook.settleEpoch(key);
        uint256 fees = uint256(lens.sleeve(pid, SN).escrowUnvested) + lens.sleeve(pid, SW).escrowUnvested;
        uint256 feeValue = fees * nav / lens.poolState(pid).totalShares;
        assertLe(feeValue, alpha / 10 + 2, "fee above 10% of alpha");
        assertApproxEqRel(feeValue, alpha / 10, 0.001e18);
    }

    function test_vestedFeesArePaidToTheCuratorAndWithdrawable() public {
        _epoch(10);
        vm.prank(curN);
        vm.expectRevert(DarwinState.NothingToClaim.selector); // nothing has vested yet
        ext.claimCuratorFees(key, SN);
        _epoch(0);
        uint256 vested = lens.sleeve(pid, SN).escrowVested;
        assertGt(vested, 0);
        vm.prank(alice);
        vm.expectRevert(DarwinState.NotCurator.selector);
        ext.claimCuratorFees(key, SN);
        vm.prank(curN);
        assertEq(ext.claimCuratorFees(key, SN), vested);
        assertEq(_shares(curN), vested);
        _assertCustody(0);
        (uint256 o0, uint256 o1) = _withdraw(curN, vested);
        assertGt(o0 + o1, 0);
        _assertClaimsExact();
    }

    function test_losingEpochClawsBackUnvestedFees() public {
        _epoch(10);
        uint256 escrow = lens.sleeve(pid, SN).escrowUnvested;
        uint256 supply = lens.poolState(pid).totalShares;
        _trend(600); // narrow (-300, 300) is left behind: far below HODL
        Sleeve memory s = lens.sleeve(pid, SN);
        assertLt(uint256(s.escrowUnvested) + s.escrowVested, escrow, "nothing clawed back");
        assertLt(lens.poolState(pid).totalShares, supply, "clawback should shrink supply");
        _assertCustody(0);
    }

    /// The other half of the scoring fix: a depositor's withdrawal must never trigger a curator's clawback.
    function test_withdrawalNeverClawsBack() public {
        _epoch(10);
        uint256 escrow = lens.sleeve(pid, SN).escrowUnvested;
        _withdraw(alice, _shares(alice) * 9 / 10);
        _epoch(0);
        Sleeve memory s = lens.sleeve(pid, SN);
        assertGe(uint256(s.escrowUnvested) + s.escrowVested, escrow, "a withdrawal burned escrow");
    }

    /// A dust sleeve with an absurd return can't overflow the track record and block settlement.
    function test_extremeReturnCannotBlockSettlement() public {
        h.harnessSetStartValue(key, SN, 1);
        _epoch(2);
        assertLe(lens.sleeve(pid, SN).cumAlphaWad, 100e18);
        assertEq(lens.poolState(pid).epochIndex, 2);
    }

    /*//////////////////////////////////////////////////////////////
                         STAKE, EXIT, SLOT REUSE
    //////////////////////////////////////////////////////////////*/

    function _enter(address who) internal returns (uint8 id, uint128 stake) {
        _fundAndDeposit(who);
        stake = uint128(_shares(who));
        vm.prank(who);
        id = ext.registerSleeve(key, wide, 500, stake);
    }

    function _fundAndDeposit(address who) internal {
        _fund(who);
        _deposit(who, 10e18, 10e18);
    }

    function test_exitTimelockAndPayout() public {
        (uint8 id, uint128 stake) = _enter(bob);
        _epoch(0);
        vm.prank(alice);
        vm.expectRevert(DarwinState.NotCurator.selector);
        ext.requestCuratorExit(key, id);
        vm.prank(bob);
        ext.requestCuratorExit(key, id);
        assertEq(uint8(lens.sleeve(pid, id).status), uint8(SleeveStatus.Probation), "exit waits for settlement");
        _epoch(0);
        assertEq(uint8(lens.sleeve(pid, id).status), uint8(SleeveStatus.Retired));
        (uint128 owed, uint64 unlockAt) = ext.exitClaim(pid, bob);
        assertEq(owed, stake);
        _assertCustody(stake);
        vm.prank(bob);
        vm.expectRevert(DarwinState.ExitLocked.selector);
        ext.claimExit(key);
        vm.warp(unlockAt);
        vm.prank(bob);
        assertEq(ext.claimExit(key), stake);
        assertEq(_shares(bob), stake);
        _assertCustody(0);
        vm.prank(bob);
        vm.expectRevert(DarwinState.NothingToClaim.selector);
        ext.claimExit(key);
    }

    function test_liveExitForfeitsUnvestedAndReturnsCapital() public {
        _epoch(10);
        assertGt(lens.sleeve(pid, SN).escrowUnvested, 0);
        vm.prank(curN);
        ext.requestCuratorExit(key, SN);
        _epoch(0);
        Sleeve memory s = lens.sleeve(pid, SN);
        assertEq(uint8(s.status), uint8(SleeveStatus.Retired));
        assertEq(uint256(s.escrowUnvested) + s.escrowVested + s.idle0 + s.idle1 + s.nPos, 0, "not fully drained");
        assertEq(lens.poolState(pid).liveCount, 2);
        _assertCustody(0);
        _assertClaimsExact();
    }

    function test_passiveExpertCannotExit() public {
        vm.prank(address(0xA));
        vm.expectRevert(DarwinState.PassiveExpert.selector);
        ext.requestCuratorExit(key, 0);
    }

    /// The D9 flaw: dust stakes and dead slots could fill the 32-slot registry forever. Stakes now have a floor and
    /// retired slots are reused, so any number of entries leaves the registry the same size.
    function test_registryCannotBeExhausted() public {
        _deposit(bob, 200e18, 200e18);
        uint128 stake = uint128(_shares(bob) / 50);
        for (uint256 i; i < 40; ++i) {
            vm.prank(bob);
            uint8 id = ext.registerSleeve(key, wide, 0, stake);
            assertEq(id, 3, "slot not reused");
            vm.prank(bob);
            ext.requestCuratorExit(key, id);
            _epoch(0);
        }
        assertEq(lens.poolState(pid).sleeveCount, 4);
        (uint128 owed,) = ext.exitClaim(pid, bob);
        assertEq(owed, uint256(stake) * 40, "stakes accumulate in one claim");
        _assertCustody(owed);
    }

    /// A reused slot starts clean: nothing of the previous curator's record, probe, vote or escrow survives.
    function test_reusedSlotIsClean() public {
        (uint8 id,) = _enter(bob);
        vm.prank(bob);
        ext.voteFee(key, id, 9000);
        _epoch(4);
        vm.prank(bob);
        ext.requestCuratorExit(key, id);
        _epoch(4);
        address carol = makeAddr("carol");
        (uint8 id2,) = _enter(carol);
        assertEq(id2, id);
        Sleeve memory s = lens.sleeve(pid, id2);
        assertEq(s.curator, carol);
        assertEq(uint256(s.feeVote) + s.epochsScored + s.strikes + s.startValue + s.unitWad + s.hwm, 0);
        assertFalse(s.exiting);
        assertEq(lens.probe(pid, id2).epochs, 0);
        vm.prank(bob);
        vm.expectRevert(DarwinState.NotCurator.selector);
        ext.voteFee(key, id2, 5000);
    }

    function test_registrationGates() public {
        _fundAndDeposit(bob);
        uint256 floorStake = lens.poolState(pid).totalShares * 10 / 10_000;
        vm.prank(bob);
        vm.expectRevert(DarwinState.StakeTooSmall.selector);
        ext.registerSleeve(key, wide, 0, uint128(floorStake - 1));
        _settle(); // now Reallocating
        vm.prank(bob);
        vm.expectRevert(DarwinState.NotActive.selector);
        ext.registerSleeve(key, wide, 0, uint128(floorStake + 1));
    }

    /// Nobody can take the passive expert's slot by registering before the genesis sleeves.
    function test_passiveSlotCannotBeSquatted() public {
        h.harnessSetLiveCount(key, 0);
        _fundAndDeposit(bob);
        uint128 stake = uint128(_shares(bob));
        vm.prank(bob);
        vm.expectRevert(DarwinState.NoPassiveExpert.selector);
        ext.registerSleeve(key, wide, 0, stake);
    }

    /*//////////////////////////////////////////////////////////////
                                FEE VOTE
    //////////////////////////////////////////////////////////////*/

    function _poolFee() internal view returns (uint24 fee) {
        (,,, fee) = poolManager.getSlot0(pid);
    }

    function test_majorityVoteMovesThePoolFee() public {
        vm.prank(curN);
        ext.voteFee(key, SN, 500);
        _settle();
        assertEq(_poolFee(), 3000, "one third of the weight moved the fee");
        while (!hook.reallocate(key, 6)) {}
        vm.prank(curW);
        ext.voteFee(key, SW, 800);
        clock = uint256(lens.poolState(pid).endsAt) + 6 minutes;
        vm.warp(clock);
        vm.expectEmit(true, true, false, true, address(hook));
        emit IDarwinEvents.PoolFeeUpdated(pid, lens.poolState(pid).epochIndex, 800);
        hook.settleEpoch(key);
        assertEq(_poolFee(), 800, "median of 500 / 800 / 3000");
    }

    function test_voteAccessAndBounds() public {
        vm.prank(alice);
        vm.expectRevert(DarwinState.NotCurator.selector);
        ext.voteFee(key, SN, 500);
        vm.startPrank(curN);
        vm.expectRevert(DarwinState.FeeOutOfBounds.selector);
        ext.voteFee(key, SN, 99);
        vm.expectRevert(DarwinState.FeeOutOfBounds.selector);
        ext.voteFee(key, SN, 10_001);
        ext.voteFee(key, SN, 10_000);
        ext.voteFee(key, SN, 0); // withdraw the vote
        vm.stopPrank();
        assertEq(lens.sleeve(pid, SN).feeVote, 0);
    }

    function _assertClaimsExact() internal view {
        (uint256 l0, uint256 l1) = _ledger();
        assertEq(_claims(c0), l0, "claims0 != ledger0");
        assertEq(_claims(c1), l1, "claims1 != ledger1");
    }
}
