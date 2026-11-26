// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {DarwinTestBase} from "../utils/DarwinTestBase.sol";
import {MockStrategy} from "../utils/mocks/MockStrategy.sol";
import {DarwinHandler} from "./handlers/DarwinHandler.sol";
import {PoolState, PoolConfig, Sleeve, SleeveStatus, Phase} from "../../src/types/DarwinTypes.sol";

/// @notice Stateful invariants INV-1...9 over random sequences of every public action (see DarwinHandler).
///         Three genesis sleeves: passive full range, a narrow staked sleeve (capacity-capped) and a wide one.
contract DarwinInvariants is DarwinTestBase {
    using StateLibrary for IPoolManager;

    uint256 internal constant T0 = 1_000_000;

    DarwinHandler internal handler;
    address[] internal actors;
    address internal carol = makeAddr("carol");

    /// Probation of 2 epochs (production: 24), so promotions and expiries happen within one run. The remainder range
    /// is on, so every invariant also covers sleeves holding a hook-placed leftover range.
    function _poolConfig() internal view override returns (PoolConfig memory c) {
        c = defaultConfig(oracle);
        c.probationEpochs = 2;
        c.remainderWidth = 600;
    }

    function setUp() public override {
        vm.warp(T0);
        super.setUp();
        _fund(carol);
        _fund(address(this));

        MockStrategy passive = new MockStrategy();
        passive.set(TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 0, 0);
        MockStrategy narrow = new MockStrategy();
        narrow.set(-300, 300, 0, 0);
        MockStrategy wide = new MockStrategy();
        wide.set(-3000, 3000, 300, 600);

        // the owner seeds the vault, then stakes part of its shares behind the narrow sleeve (cap = k x stake / NAV)
        hook.deposit(key, 1000e18, 1000e18, 0, address(this));
        ext.registerGenesisSleeve(key, address(0xA), passive, 0, 0);
        ext.registerGenesisSleeve(key, address(0xB), narrow, 1000, uint128(_shares(address(this)) / 100));
        ext.registerGenesisSleeve(key, address(0xC), wide, 1000, 0);
        _deposit(alice, 500e18, 500e18);
        hook.settleEpoch(key);
        while (!hook.reallocate(key, 6)) {}

        actors.push(alice);
        actors.push(bob);
        actors.push(carol);
        MockStrategy[] memory strats = new MockStrategy[](2);
        strats[0] = narrow;
        strats[1] = wide;
        handler = new DarwinHandler(hook, lens, poolManager, oracle, key, actors, strats, T0);

        bytes4[] memory sel = new bytes4[](18);
        sel[0] = DarwinHandler.deposit.selector;
        sel[1] = DarwinHandler.withdraw.selector;
        sel[2] = DarwinHandler.withdrawTiny.selector;
        sel[3] = DarwinHandler.roundTrip.selector;
        sel[4] = DarwinHandler.swapNear.selector;
        sel[5] = DarwinHandler.swapFar.selector;
        sel[6] = DarwinHandler.moveOracle.selector;
        sel[7] = DarwinHandler.warp.selector;
        sel[8] = DarwinHandler.setRange.selector;
        sel[9] = DarwinHandler.rebalance.selector;
        sel[10] = DarwinHandler.outsiderAdd.selector;
        sel[11] = DarwinHandler.settle.selector;
        sel[12] = DarwinHandler.reallocate.selector;
        sel[13] = DarwinHandler.nextEpoch.selector;
        sel[14] = DarwinHandler.registerProbation.selector;
        sel[15] = DarwinHandler.curatorAction.selector;
        sel[16] = DarwinHandler.longWarp.selector;
        sel[17] = DarwinHandler.churn.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: sel}));
        targetContract(address(handler));
    }

    /// INV-1: the hook's ERC-6909 claim balance covers every internal ledger (buffer + idle).
    function invariant_INV1_claimSolvency() public view {
        _assertClaimSolvency();
    }

    /// INV-2: every recorded position equals the PoolManager's position at the sleeve's salt.
    function invariant_INV2_positionMirror() public view {
        PoolState memory ps = lens.poolState(pid);
        for (uint8 i; i < ps.sleeveCount; ++i) {
            Sleeve memory s = lens.sleeve(pid, i);
            assertLe(s.nPos, 2, "INV-2 nPos");
            for (uint256 j; j < s.nPos; ++j) {
                (uint128 l,,) = poolManager.getPositionInfo(
                    pid, address(hook), s.pos[j].tickLower, s.pos[j].tickUpper, bytes32(uint256(i))
                );
                assertEq(l, s.pos[j].liquidity, "INV-2 liquidity");
            }
        }
    }

    /// INV-3: shares are conserved (every holder sums to the supply) and no reallocation loses NAV beyond rounding.
    function invariant_INV3_shareConservation() public view {
        uint256 id = hook.shareId(pid);
        uint256 sum = hook.balanceOf(address(hook), id) + hook.balanceOf(address(this), id);
        for (uint256 i; i < actors.length; ++i) {
            sum += hook.balanceOf(actors[i], id);
        }
        sum += hook.balanceOf(address(0xA), id) + hook.balanceOf(address(0xB), id) + hook.balanceOf(address(0xC), id);
        assertEq(sum, lens.poolState(pid).totalShares, "INV-3 supply");
        assertEq(handler.ghostReallocDrop(), 0, "INV-3 reallocation lost NAV");
    }

    /// INV-4: weights are normalised over live sleeves and respect floors and caps.
    function invariant_INV4_weights() public view {
        PoolState memory ps = lens.poolState(pid);
        uint256 sum;
        for (uint8 i; i < ps.sleeveCount; ++i) {
            Sleeve memory s = lens.sleeve(pid, i);
            if (s.status != SleeveStatus.Live) assertEq(s.weightWad, 0, "INV-4 non-live weight");
            sum += s.weightWad;
        }
        assertLe(sum, 1e18, "INV-4 sum");
        assertGt(lens.sleeve(pid, 0).weightWad, 0, "INV-4 passive expert");
        assertEq(handler.ghostWeightBreach(), 0, "INV-4 floor/cap at settle");
    }

    /// INV-5: no deposit -> withdraw round trip returns more than it put in.
    function invariant_INV5_noFreeLunch() public view {
        assertEq(handler.ghostFreeLunch(), 0, "INV-5 free lunch");
    }

    /// INV-6: a withdrawal never takes more than its pro-rata slice of any component.
    function invariant_INV6_withdrawFairness() public view {
        assertEq(handler.ghostUnfair(), 0, "INV-6 above pro-rata");
    }

    /// INV-7: rebalances conserve value within maxValueLossBps at the oracle price.
    function invariant_INV7_rebalanceConservesValue() public view {
        assertEq(handler.ghostRebalanceLoss(), 0, "INV-7");
    }

    /// INV-8: only hook-owned liquidity exists: active liquidity is exactly the hook's in-range positions.
    function invariant_INV8_exclusivity() public view {
        (, int24 tick,,) = poolManager.getSlot0(pid);
        uint256 inRange;
        PoolState memory ps = lens.poolState(pid);
        for (uint8 i; i < ps.sleeveCount; ++i) {
            Sleeve memory s = lens.sleeve(pid, i);
            for (uint256 j; j < s.nPos; ++j) {
                if (s.pos[j].tickLower <= tick && tick < s.pos[j].tickUpper) inRange += s.pos[j].liquidity;
            }
        }
        assertEq(poolManager.getLiquidity(pid), inRange, "INV-8 active liquidity");
        assertEq(handler.ghostOutsiderAdded(), 0, "INV-8 outsider");
    }

    /// INV-9: epochs only move forward, each settles once, and an Active pool has no reallocation in flight.
    function invariant_INV9_epochs() public view {
        PoolState memory ps = lens.poolState(pid);
        assertGe(ps.epochIndex, 1, "INV-9 genesis");
        if (ps.phase == Phase.Active) assertEq(ps.cursor, 0, "INV-9 cursor");
        assertEq(handler.ghostEpochBreach(), 0, "INV-9");
    }

    /// INV-10: probation sleeves hold no LP capital: zero weight, zero target, and at most a dust probe.
    function invariant_INV10_probationHoldsOnlyDust() public view {
        PoolState memory ps = lens.poolState(pid);
        for (uint8 i; i < ps.sleeveCount; ++i) {
            Sleeve memory s = lens.sleeve(pid, i);
            if (s.status != SleeveStatus.Probation) continue;
            assertEq(s.weightWad, 0, "INV-10 weight");
            assertEq(s.targetValue, 0, "INV-10 target");
            assertLe(s.nPos, 1, "INV-10 more than a probe");
            if (s.nPos == 1) assertEq(s.pos[0].liquidity <= 1e4, true, "INV-10 probe above dust liquidity");
            (uint256 v,,) = ext.sleeveValueAt(pid, i, oracle.price());
            assertLe(v, 1e6, "INV-10 probation value above dust");
        }
    }

    /// INV-11: the registry is consistent: counters match statuses, the cap holds, the passive expert stays live.
    function invariant_INV11_registry() public view {
        PoolState memory ps = lens.poolState(pid);
        uint256 live;
        uint256 probation;
        for (uint8 i; i < ps.sleeveCount; ++i) {
            SleeveStatus st = lens.sleeve(pid, i).status;
            if (st == SleeveStatus.Live) live++;
            else if (st == SleeveStatus.Probation) probation++;
        }
        assertEq(live, ps.liveCount, "INV-11 liveCount");
        assertEq(probation, ps.probationCount, "INV-11 probationCount");
        assertLe(ps.sleeveCount, 32, "INV-11 cap");
        assertLe(ps.liveCount, lens.poolConfig(pid).maxLive, "INV-11 maxLive");
        assertLe(ps.probationCount, lens.poolConfig(pid).maxProbation, "INV-11 maxProbation");
        assertEq(uint8(lens.sleeve(pid, 0).status), uint8(SleeveStatus.Live), "INV-11 passive expert");
    }

    /// INV-12: share custody: the hook holds exactly the stakes, fee escrows and exit claims it owes.
    function invariant_INV12_shareCustody() public view {
        PoolState memory ps = lens.poolState(pid);
        uint256 owed;
        for (uint8 i; i < ps.sleeveCount; ++i) {
            Sleeve memory s = lens.sleeve(pid, i);
            owed += uint256(s.stakeShares) + s.escrowUnvested + s.escrowVested;
            assertLe(s.vestLeft, 24, "INV-12 vesting clock");
            if (s.escrowUnvested > 0) assertGt(s.vestLeft, 0, "INV-12 unvested without a clock");
            if (s.status == SleeveStatus.Retired) {
                assertEq(uint256(s.stakeShares) + s.escrowUnvested + s.escrowVested, 0, "INV-12 retired sleeve owed");
            }
        }
        for (uint256 i; i < actors.length; ++i) {
            (uint128 c,) = ext.exitClaim(pid, actors[i]);
            owed += c;
        }
        for (uint160 g = 0xA; g <= 0xC; ++g) {
            (uint128 c,) = ext.exitClaim(pid, address(g));
            owed += c;
        }
        assertEq(hook.balanceOf(address(hook), hook.shareId(pid)), owed, "INV-12 custody");
    }

    /// INV-13: depositor flows never move a curator's score.
    function invariant_INV13_flowsDoNotMoveScores() public view {
        assertEq(handler.ghostScoreMoved(), 0, "INV-13");
    }

    function afterInvariant() public view {
        console2.log("settle", handler.calls("settle"), "reallocate", handler.calls("reallocate"));
        console2.log("nextEpoch", handler.calls("nextEpoch"), "epoch", lens.poolState(pid).epochIndex);
        console2.log("vote", handler.calls("vote"), "claimFees", handler.calls("claimFees"));
        console2.log("feeAccrued", handler.calls("feeAccrued"), "escrowBurned", handler.calls("escrowBurned"));
        console2.log("promoted", handler.calls("promoted"), "probationEnded", handler.calls("probationEnded"));
        console2.log("exit", handler.calls("exit"), "claimExit", handler.calls("claimExit"));
        console2.log("registerProbation", handler.calls("registerProbation"), "live", lens.poolState(pid).liveCount);
        console2.log("deposit", handler.calls("deposit"), "withdraw", handler.calls("withdraw"));
        console2.log("roundTrip", handler.calls("roundTrip"), "rebalance", handler.calls("rebalance"));
        console2.log("maxReallocDrop", handler.maxReallocDrop(), "maxUnfairDust", handler.maxUnfairDust());
    }
}
