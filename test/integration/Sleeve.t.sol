// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {stdError} from "forge-std/StdError.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {Ownable} from "solady/auth/Ownable.sol";

import {DarwinTestBase} from "../utils/DarwinTestBase.sol";
import {MockStrategy} from "../utils/mocks/MockStrategy.sol";
import {DarwinHookHarness} from "../utils/mocks/DarwinHookHarness.sol";
import {DarwinState} from "../../src/modules/DarwinState.sol";
import {SleeveModule} from "../../src/modules/SleeveModule.sol";
import {SleeveLogic} from "../../src/libraries/SleeveLogic.sol";
import {Guardrails} from "../../src/libraries/Guardrails.sol";
import {ShareMath} from "../../src/libraries/ShareMath.sol";
import {MarkToOracle} from "../../src/libraries/MarkToOracle.sol";
import {PriceMath} from "../../src/libraries/PriceMath.sol";
import {IOracleAdapter} from "../../src/interfaces/IOracleAdapter.sol";
import {PoolConfig, Sleeve, SleeveStatus} from "../../src/types/DarwinTypes.sol";

/// @notice Sleeve registry, salted positions, base+limit placement, guardrails, attribution and the withdraw fee split.
contract SleeveTest is DarwinTestBase {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    MockStrategy internal strat;
    DarwinHookHarness internal h;

    function _hookArtifact() internal pure override returns (string memory) {
        return "DarwinHookHarness.sol:DarwinHookHarness";
    }

    function setUp() public override {
        vm.warp(1_000_000);
        super.setUp();
        h = DarwinHookHarness(address(hook));
        strat = new MockStrategy();
        strat.set(-600, 600, 0, 0);
        _deposit(alice, 1000e18, 1000e18);
    }

    function _genesis(MockStrategy s) internal returns (uint8 id) {
        id = ext.registerGenesisSleeve(key, address(0xC0FFEE), s, 1000, 0);
    }

    function _funded(MockStrategy s, uint128 amt) internal returns (uint8 id) {
        id = _genesis(s);
        h.harnessFundSleeve(key, id, amt, amt);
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

    function _pmBal(Currency c) internal view returns (uint256) {
        return IERC20(Currency.unwrap(c)).balanceOf(address(poolManager));
    }

    /// INV-2 (position mirror): internal PositionRefs equal the PoolManager's positions.
    function _assertMirror(uint8 sid) internal view {
        Sleeve memory s = lens.sleeve(pid, sid);
        for (uint256 j; j < s.nPos; ++j) {
            (uint128 l,,) = poolManager.getPositionInfo(
                pid, address(hook), s.pos[j].tickLower, s.pos[j].tickUpper, bytes32(uint256(sid))
            );
            assertEq(l, s.pos[j].liquidity, "INV-2 mirror");
        }
    }

    /// Exact INV-1 for the claims ledger: hook claims == buffer + sum(idle).
    function _assertClaimsExact() internal view {
        (uint256 l0, uint256 l1) = _ledger();
        assertEq(_claims(c0), l0, "claims0 != ledger0");
        assertEq(_claims(c1), l1, "claims1 != ledger1");
    }

    /*//////////////////////////////////////////////////////////////
                              REGISTRATION
    //////////////////////////////////////////////////////////////*/

    /// Curators can only enter once the passive expert exists.
    function _seedPassive() internal returns (uint128 stake) {
        ext.registerGenesisSleeve(key, address(0xA), strat, 0, 0);
        stake = uint128(_shares(alice) / 10);
    }

    function test_registerSleeveEntersProbationAndLocksStake() public {
        uint256 stake = _seedPassive();
        vm.prank(alice);
        uint8 id = ext.registerSleeve(key, strat, 1500, uint128(stake));
        Sleeve memory s = lens.sleeve(pid, id);
        assertEq(uint8(s.status), uint8(SleeveStatus.Probation));
        assertEq(s.curator, alice);
        assertEq(s.stakeShares, stake);
        assertEq(hook.balanceOf(address(hook), hook.shareId(pid)), stake);
        assertEq(lens.poolState(pid).probationCount, 1);
    }

    function test_registerRejectsHighPerfFee() public {
        uint128 stake = _seedPassive();
        vm.prank(alice);
        vm.expectRevert(DarwinState.PerfFeeTooHigh.selector);
        ext.registerSleeve(key, strat, 2001, stake);
    }

    function test_registerRejectsNonContractStrategy() public {
        uint128 stake = _seedPassive();
        vm.prank(alice);
        vm.expectRevert(SleeveLogic.StrategyFailed.selector);
        ext.registerSleeve(key, MockStrategy(address(0xdead)), 100, stake);
    }

    function test_registerRejectsStakeAboveBalance() public {
        uint128 stake = _seedPassive();
        assertEq(_shares(bob), 0);
        vm.prank(bob);
        vm.expectRevert(stdError.arithmeticError);
        ext.registerSleeve(key, strat, 100, stake);
    }

    function test_probationCapEnforced() public {
        uint128 stake = _seedPassive();
        for (uint256 i; i < 4; ++i) {
            vm.prank(alice);
            ext.registerSleeve(key, strat, 100, stake);
        }
        vm.prank(alice);
        vm.expectRevert(DarwinState.TooManySleeves.selector);
        ext.registerSleeve(key, strat, 100, stake);
    }

    function test_genesisOnlyOwner() public {
        vm.prank(alice);
        vm.expectRevert(Ownable.Unauthorized.selector);
        ext.registerGenesisSleeve(key, alice, strat, 0, 0);
    }

    function test_genesisOnlyAtEpochZero() public {
        h.harnessSetEpoch(key, 1);
        vm.expectRevert(DarwinState.NotGenesis.selector);
        ext.registerGenesisSleeve(key, alice, strat, 0, 0);
    }

    function test_liveCapEnforced() public {
        for (uint256 i; i < 8; ++i) {
            _genesis(strat);
        }
        vm.expectRevert(DarwinState.TooManySleeves.selector);
        _genesis(strat);
    }

    /*//////////////////////////////////////////////////////////////
                               PLACEMENT
    //////////////////////////////////////////////////////////////*/

    function test_rebalancePlacesBaseAndLimitWithSalt() public {
        // base around the oracle, limit one-sided above it
        strat.set(-600, 600, 60, 660);
        // fund unevenly so the limit position gets the remainder
        uint8 id = _genesis(strat);
        h.harnessFundSleeve(key, id, 100e18, 40e18);
        hook.rebalanceSleeve(key, id);

        Sleeve memory s = lens.sleeve(pid, id);
        assertEq(s.nPos, 2);
        assertEq(s.pos[0].tickLower, -600);
        assertEq(s.pos[1].tickLower, 60);
        assertGt(s.pos[0].liquidity, 0);
        assertGt(s.pos[1].liquidity, 0);
        // the limit range is above the price, so it is token0-only; base used up all token1
        assertLt(s.idle1, 1e6);
        _assertMirror(id);
        _assertClaimsExact();
    }

    /// Claims-only: a rebalance moves no ERC-20 and leaves the PoolManager's token balances unchanged.
    function test_rebalanceIsClaimsOnly() public {
        uint8 id = _funded(strat, 200e18);
        hook.rebalanceSleeve(key, id);
        _swap(true, 5e18);
        _swap(false, 7e18);
        vm.warp(block.timestamp + 10 minutes);
        strat.set(-1200, 1200, 0, 0);

        uint256 pm0 = _pmBal(c0);
        uint256 pm1 = _pmBal(c1);
        vm.recordLogs();
        hook.rebalanceSleeve(key, id);
        assertEq(_countErc20Transfers(vm.getRecordedLogs()), 0, "ERC-20 Transfer during rebalance");
        assertEq(_pmBal(c0), pm0);
        assertEq(_pmBal(c1), pm1);
        _assertMirror(id);
        _assertClaimsExact();
    }

    function test_rebalanceRateLimited() public {
        uint8 id = _funded(strat, 10e18);
        hook.rebalanceSleeve(key, id);
        vm.expectRevert(SleeveModule.RateLimited.selector);
        hook.rebalanceSleeve(key, id);
        vm.warp(block.timestamp + 5 minutes);
        hook.rebalanceSleeve(key, id);
    }

    function test_rebalanceRequiresLiveSleeve() public {
        uint128 stake = _seedPassive();
        vm.prank(alice);
        uint8 id = ext.registerSleeve(key, strat, 100, stake);
        vm.expectRevert(SleeveModule.NotLive.selector);
        hook.rebalanceSleeve(key, id);
    }

    function test_rebalanceUnknownSleeve() public {
        vm.expectRevert(SleeveModule.UnknownSleeve.selector);
        hook.rebalanceSleeve(key, 7);
    }

    function test_rebalanceRequiresFreshOracle() public {
        uint8 id = _funded(strat, 10e18);
        oracle.setFresh(false);
        vm.expectRevert(IOracleAdapter.StaleOracle.selector);
        hook.rebalanceSleeve(key, id);
    }

    function test_rebalanceRequiresPoolNearOracle() public {
        uint8 id = _funded(strat, 10e18);
        oracle.set(TickMath.getSqrtPriceAtTick(200)); // 2% away, band is 50 bps
        vm.expectPartialRevert(PriceMath.PriceDeviation.selector);
        hook.rebalanceSleeve(key, id);
    }

    /*//////////////////////////////////////////////////////////////
                         GUARDRAILS (via the hook)
    //////////////////////////////////////////////////////////////*/

    function _expectRebalanceRevert(int24 bl, int24 bu, int24 ll, int24 lu, bytes4 err) internal {
        uint8 id = _funded(strat, 10e18);
        strat.set(bl, bu, ll, lu);
        vm.expectRevert(err);
        hook.rebalanceSleeve(key, id);
    }

    function test_guardMisaligned() public {
        _expectRebalanceRevert(-601, 600, 0, 0, Guardrails.Misaligned.selector);
    }

    function test_guardEmptyRange() public {
        _expectRebalanceRevert(600, 600, 0, 0, Guardrails.EmptyRange.selector);
    }

    function test_guardTooNarrow() public {
        _expectRebalanceRevert(-60, 0, 0, 0, Guardrails.WidthOutOfBounds.selector);
    }

    function test_guardTooWide() public {
        _expectRebalanceRevert(-12_000, 12_000, 0, 0, Guardrails.WidthOutOfBounds.selector);
    }

    function test_guardBaseMustContainOracle() public {
        _expectRebalanceRevert(60, 660, 0, 0, Guardrails.BaseMustContainOracle.selector);
    }

    function test_guardBaseOffCentre() public {
        // contains tick 0 but centred 4,800 ticks away (maxOffset 1,200)
        _expectRebalanceRevert(-60, 9600, 0, 0, Guardrails.OffsetTooLarge.selector);
    }

    function test_guardLimitMustBeOneSided() public {
        _expectRebalanceRevert(-600, 600, -60, 60, Guardrails.LimitMustBeOneSided.selector);
    }

    function test_guardLimitTooFar() public {
        _expectRebalanceRevert(-600, 600, 3000, 3600, Guardrails.OffsetTooLarge.selector);
    }

    function test_guardOutOfBounds() public {
        _expectRebalanceRevert(-600, 600, 887_220, 887_280, Guardrails.OutOfBounds.selector);
    }

    function test_fullRangeAlwaysAllowed() public {
        uint8 id = _funded(strat, 10e18);
        strat.set(TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 0, 0);
        hook.rebalanceSleeve(key, id);
        assertGt(lens.sleeve(pid, id).pos[0].liquidity, 0);
    }

    /*//////////////////////////////////////////////////////////////
                         STRATEGY ISOLATION
    //////////////////////////////////////////////////////////////*/

    function _expectStrategyFailure(MockStrategy.Mode m) internal {
        uint8 id = _funded(strat, 10e18);
        strat.setMode(m);
        vm.expectRevert(SleeveLogic.StrategyFailed.selector);
        hook.rebalanceSleeve(key, id);
    }

    function test_strategyRevertIsContained() public {
        _expectStrategyFailure(MockStrategy.Mode.Revert);
    }

    function test_strategyInfiniteLoopIsGasCapped() public {
        uint8 id = _funded(strat, 10e18);
        strat.setMode(MockStrategy.Mode.Loop);
        uint256 g = gasleft();
        vm.expectRevert(SleeveLogic.StrategyFailed.selector);
        hook.rebalanceSleeve(key, id);
        assertLt(g - gasleft(), 400_000, "strategy gas not capped");
    }

    function test_strategyReturnBombRejected() public {
        _expectStrategyFailure(MockStrategy.Mode.ReturnBomb);
    }

    function test_strategyShortReturnRejected() public {
        _expectStrategyFailure(MockStrategy.Mode.ShortReturn);
    }

    function test_strategyInvalidInt24Rejected() public {
        uint8 id = _funded(strat, 10e18);
        strat.setMode(MockStrategy.Mode.BadInt24);
        vm.expectRevert();
        hook.rebalanceSleeve(key, id);
    }

    /*//////////////////////////////////////////////////////////////
                             ATTRIBUTION
    //////////////////////////////////////////////////////////////*/

    /// Two sleeves on the SAME range: the PoolManager keeps them as separate positions (salt = sleeveId), and each
    /// sleeve's fees are exactly L_i * dFeeGrowthInside / 2^128, so the split is exactly pro rata to liquidity.
    function test_overlappingRangesAttributeFeesExactly() public {
        uint8 a = _funded(strat, 100e18);
        uint8 b = _funded(strat, 300e18);
        hook.rebalanceSleeve(key, a);
        hook.rebalanceSleeve(key, b);
        uint128 la = lens.sleeve(pid, a).pos[0].liquidity;
        uint128 lb = lens.sleeve(pid, b).pos[0].liquidity;
        assertApproxEqRel(uint256(lb), uint256(la) * 3, 1e12); // ~3x liquidity

        for (uint256 i; i < 6; ++i) {
            _swap(i % 2 == 0, 3e18 + i * 1e18);
        }

        (uint256 fg0, uint256 fg1) = poolManager.getFeeGrowthInside(pid, -600, 600);
        (uint128 pla, uint256 a0last, uint256 a1last) =
            poolManager.getPositionInfo(pid, address(hook), -600, 600, bytes32(uint256(a)));
        (uint128 plb, uint256 b0last, uint256 b1last) =
            poolManager.getPositionInfo(pid, address(hook), -600, 600, bytes32(uint256(b)));
        assertEq(pla, la);
        assertEq(plb, lb);
        assertEq(a0last, b0last); // both positions opened at the same fee-growth checkpoint
        assertEq(a1last, b1last);

        uint256 fa0 = FullMath.mulDiv(la, fg0 - a0last, FixedPoint128.Q128);
        uint256 fb0 = FullMath.mulDiv(lb, fg0 - b0last, FixedPoint128.Q128);
        uint256 fa1 = FullMath.mulDiv(la, fg1 - a1last, FixedPoint128.Q128);
        uint256 fb1 = FullMath.mulDiv(lb, fg1 - b1last, FixedPoint128.Q128);
        assertGt(fa0, 0);
        assertGt(fa1, 0);
        // exact proportionality up to the floor in each term: |fb*la - fa*lb| < la + lb
        assertLt(_absDiff(fb0 * la, fa0 * lb), uint256(la) + lb);
        assertLt(_absDiff(fb1 * la, fa1 * lb), uint256(la) + lb);

        // collecting through a rebalance credits each sleeve's idle with exactly its own fees
        uint256 idleA0 = lens.sleeve(pid, a).idle0;
        vm.warp(block.timestamp + 10 minutes);
        (uint160 sp,,,) = poolManager.getSlot0(pid);
        (uint256 pa0,) = MarkToOracle.amountsAt(sp, -600, 600, la);
        strat.set(-1200, 1200, 0, 0); // move out so the whole position (principal + fees) is collected
        hook.rebalanceSleeve(key, a);
        Sleeve memory sa = lens.sleeve(pid, a);
        (uint256 now0,) = MarkToOracle.amountsAt(sp, sa.pos[0].tickLower, sa.pos[0].tickUpper, sa.pos[0].liquidity);
        // idle_before + principal + own fees - redeployed (rounded up by the PM) == idle_after, within rounding
        assertApproxEqAbs(idleA0 + pa0 + fa0, sa.idle0 + now0, 4);
        _assertClaimsExact();
    }

    /*//////////////////////////////////////////////////////////////
                   WITHDRAW FEE SPLIT (moved from D2)
    //////////////////////////////////////////////////////////////*/

    /// A partial withdrawal gets principal_f + floor(fees * f); the rest of the fees stay with the sleeve.
    function test_withdrawSplitsFeesExactly() public {
        uint8 id = _funded(strat, 400e18);
        hook.rebalanceSleeve(key, id);
        for (uint256 i; i < 6; ++i) {
            _swap(i % 2 == 0, 4e18 + i * 1e18);
        }

        uint256 supply = lens.poolState(pid).totalShares;
        uint256 shares = _shares(alice) / 2;
        Sleeve memory s = lens.sleeve(pid, id);
        uint128 l = s.pos[0].liquidity;
        (uint256 fg0, uint256 fg1) = poolManager.getFeeGrowthInside(pid, -600, 600);
        (, uint256 last0, uint256 last1) =
            poolManager.getPositionInfo(pid, address(hook), -600, 600, bytes32(uint256(id)));
        uint256 f0 = FullMath.mulDiv(l, fg0 - last0, FixedPoint128.Q128);
        uint256 f1 = FullMath.mulDiv(l, fg1 - last1, FixedPoint128.Q128);
        uint128 lRemove = uint128(ShareMath.portion(l, shares, supply));
        (uint160 sp,,,) = poolManager.getSlot0(pid);
        (uint256 p0, uint256 p1) = MarkToOracle.amountsAt(sp, -600, 600, lRemove);

        uint256 e0 = ShareMath.portion(lens.poolState(pid).buffer0, shares, supply)
            + ShareMath.portion(s.idle0, shares, supply) + p0 + ShareMath.portion(f0, shares, supply);
        uint256 e1 = ShareMath.portion(lens.poolState(pid).buffer1, shares, supply)
            + ShareMath.portion(s.idle1, shares, supply) + p1 + ShareMath.portion(f1, shares, supply);
        uint256 idleAfter0 =
            s.idle0 - ShareMath.portion(s.idle0, shares, supply) + f0 - ShareMath.portion(f0, shares, supply);
        uint256 idleAfter1 =
            s.idle1 - ShareMath.portion(s.idle1, shares, supply) + f1 - ShareMath.portion(f1, shares, supply);

        (uint256 o0, uint256 o1) = _withdraw(alice, shares);
        assertEq(o0, e0, "token0 out");
        assertEq(o1, e1, "token1 out");
        Sleeve memory s2 = lens.sleeve(pid, id);
        assertEq(s2.idle0, idleAfter0, "sleeve keeps the remaining fees (0)");
        assertEq(s2.idle1, idleAfter1, "sleeve keeps the remaining fees (1)");
        assertEq(s2.pos[0].liquidity, l - lRemove);
        _assertMirror(id);
        _assertClaimsExact();
    }

    /// Full exit after trading: every component is paid out pro rata and the ledger stays exactly backed.
    function test_fullExitAfterTradingIsSolvent() public {
        uint8 a = _funded(strat, 300e18);
        strat.set(-600, 600, 60, 660);
        uint8 b = _funded(strat, 200e18);
        hook.rebalanceSleeve(key, a);
        hook.rebalanceSleeve(key, b);
        for (uint256 i; i < 8; ++i) {
            _swap(i % 2 == 1, 2e18 + i * 5e17);
        }
        _deposit(bob, 10e18, 10e18);
        _withdraw(alice, _shares(alice));
        _withdraw(bob, _shares(bob));
        assertEq(lens.poolState(pid).totalShares, 0);
        _assertClaimsExact();
        _assertMirror(a);
        _assertMirror(b);
    }

    /*//////////////////////////////////////////////////////////////
                          VALUE CONSERVATION
    //////////////////////////////////////////////////////////////*/

    /// Placing liquidity at a pool price away from the oracle loses value at the oracle price; a tight epsilon
    /// rejects it. (This is what stops a manipulated pool price from being locked into a sleeve.)
    function test_valueConservationRejectsLossyPlacement() public {
        uint8 id = _lossySetup(1);
        vm.expectPartialRevert(Guardrails.ValueNotConserved.selector);
        hook.rebalanceSleeve(_k2, id);
    }

    /// Control: the identical placement passes under a 50 bps epsilon, so epsilon is what rejected it above.
    function test_valueConservationAllowsSmallLoss() public {
        uint8 id = _lossySetup(50);
        hook.rebalanceSleeve(_k2, id);
        Sleeve memory s = lens.sleeve(_k2.toId(), id);
        uint160 so = TickMath.getSqrtPriceAtTick(45);
        (uint256 p0, uint256 p1) =
            MarkToOracle.amountsAt(so, s.pos[0].tickLower, s.pos[0].tickUpper, s.pos[0].liquidity);
        uint256 afterV = PriceMath.value(p0 + s.idle0, p1 + s.idle1, so);
        uint256 beforeV = PriceMath.value(100e18, 100e18, so);
        assertLt(afterV, beforeV, "placement away from the oracle loses value at the oracle price");
        assertGe(afterV * 10_000, beforeV * (10_000 - 50));
    }

    PoolKey internal _k2;

    function _lossySetup(uint16 epsBps) internal returns (uint8 id) {
        _k2 = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        PoolConfig memory cfg = defaultConfig(oracle);
        cfg.minWidth = 20;
        cfg.maxValueLossBps = epsBps;
        ext.configurePool(_k2, cfg);
        poolManager.initialize(_k2, Constants.SQRT_PRICE_1_1);
        oracle.set(TickMath.getSqrtPriceAtTick(45)); // inside the 50 bps band
        vm.prank(alice);
        hook.deposit(_k2, 100e18, 100e18, 0, alice);
        MockStrategy tight = new MockStrategy();
        tight.set(-20, 60, 0, 0); // contains oracle tick 45, centre 20 ticks away
        id = ext.registerGenesisSleeve(_k2, alice, tight, 0, 0);
        h.harnessFundSleeve(_k2, id, 100e18, 100e18);
    }

    function _absDiff(uint256 x, uint256 y) internal pure returns (uint256) {
        return x > y ? x - y : y - x;
    }
}
