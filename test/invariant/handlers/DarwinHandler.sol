// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {DarwinHook} from "../../../src/DarwinHook.sol";
import {DarwinExtension} from "../../../src/DarwinExtension.sol";
import {DarwinLens} from "../../../src/periphery/DarwinLens.sol";
import {PriceMath} from "../../../src/libraries/PriceMath.sol";
import {PoolState, Sleeve, SleeveStatus, Phase} from "../../../src/types/DarwinTypes.sol";
import {MockOracle} from "../../utils/mocks/MockOracle.sol";
import {MockStrategy} from "../../utils/mocks/MockStrategy.sol";
import {ExternalLP} from "../../utils/mocks/ExternalLP.sol";

/// @notice Drives a Darwin pool through random sequences of every public action: deposits, withdrawals (pro-rata and
///         tiny), round trips, swaps near and far from the oracle, oracle moves, time, strategy changes, rebalances,
///         settlement and batched reallocation. Properties that need a before/after view are checked here and
///         recorded as ghost maxima; the invariant contract asserts they stay zero.
contract DarwinHandler is Test {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    uint256 internal constant WAD = 1e18;

    DarwinHook public immutable hook;
    DarwinExtension public immutable ext; // the hook's address, typed for the extension's views
    DarwinLens public immutable lens;
    IPoolManager public immutable pm;
    MockOracle public immutable oracle;
    PoolSwapTest public immutable swapper;
    ExternalLP public immutable outsider;
    PoolKey internal key;
    PoolId public immutable pid;

    address[] public actors;
    MockStrategy[] public strategies; // index i drives sleeve i + 1 (sleeve 0 is passive full range)
    uint256 public clock;

    // ghost maxima: every one must stay zero
    uint256 public ghostFreeLunch; // INV-5: value out - value in of a same-block round trip, if positive
    uint256 public ghostUnfair; // INV-6: amount above the pro-rata slice of a component, beyond rounding
    uint256 public ghostReallocDrop; // INV-3: NAV drop across one reallocate call, beyond rounding
    uint256 public ghostRebalanceLoss; // INV-7: value lost by a rebalance beyond maxValueLossBps
    uint256 public ghostWeightBreach; // INV-4: a settle that broke normalisation, floor or cap
    uint256 public ghostEpochBreach; // INV-9: epoch went backwards or an epoch settled twice
    uint256 public ghostScoreMoved; // INV-13: a withdrawal changed a live sleeve's return
    uint256 public ghostOutsiderAdded; // INV-8: liquidity added by anyone but the hook

    // observed rounding, for the report
    uint256 public maxReallocDrop;
    uint256 public maxUnfairDust;

    mapping(uint32 => uint256) public settlesPerEpoch;
    uint32 public lastEpoch;
    mapping(bytes32 => uint256) public calls;

    constructor(
        DarwinHook hook_,
        DarwinLens lens_,
        IPoolManager pm_,
        MockOracle oracle_,
        PoolKey memory key_,
        address[] memory actors_,
        MockStrategy[] memory strategies_,
        uint256 clock_
    ) {
        hook = hook_;
        ext = DarwinExtension(address(hook_));
        lens = lens_;
        pm = pm_;
        oracle = oracle_;
        key = key_;
        pid = key_.toId();
        actors = actors_;
        strategies = strategies_;
        clock = clock_;
        swapper = new PoolSwapTest(pm_);
        outsider = new ExternalLP(pm_);
        MockERC20(Currency.unwrap(key_.currency0)).mint(address(this), 1e36);
        MockERC20(Currency.unwrap(key_.currency1)).mint(address(this), 1e36);
        IERC20(Currency.unwrap(key_.currency0)).approve(address(swapper), type(uint256).max);
        IERC20(Currency.unwrap(key_.currency1)).approve(address(swapper), type(uint256).max);
    }

    /*//////////////////////////////////////////////////////////////
                                 VAULT
    //////////////////////////////////////////////////////////////*/

    function deposit(uint256 seed, uint256 a0, uint256 a1) external {
        address who = _actor(seed);
        a0 = bound(a0, 0, 200e18);
        a1 = bound(a1, 0, 200e18);
        if (a0 == 0 && a1 == 0) a1 = 1e18;
        vm.prank(who);
        try hook.deposit(key, a0, a1, 0, who) {
            calls["deposit"]++;
        } catch {}
    }

    /// INV-6: every component paid out is at most the caller's pro-rata slice of it (plus per-position rounding).
    function withdraw(uint256 seed, uint256 fracBps) external {
        address who = _actor(seed);
        uint256 bal = _shares(who);
        if (bal == 0) return;
        uint256 shares = bound(fracBps, 1, 10_000) * bal / 10_000;
        if (shares == 0) shares = 1;
        _withdrawChecked(who, shares);
    }

    /// Bunni class: withdrawals small enough that some or all slices round to zero.
    function withdrawTiny(uint256 seed, uint256 shares) external {
        address who = _actor(seed);
        uint256 bal = _shares(who);
        if (bal == 0) return;
        shares = bound(shares, 1, bal < 1e9 ? bal : 1e9);
        _withdrawChecked(who, shares);
        calls["withdrawTiny"]++;
    }

    /// INV-5: deposit then immediately withdraw the minted shares (same block, nothing in between). The value
    ///        returned, at the oracle price that priced the deposit, must not exceed the value deposited.
    function roundTrip(uint256 seed, uint256 a0, uint256 a1) external {
        address who = _actor(seed);
        a0 = bound(a0, 0, 500e18);
        a1 = bound(a1, 0, 500e18);
        if (a0 == 0 && a1 == 0) a0 = 1e18;
        vm.prank(who);
        try hook.deposit(key, a0, a1, 0, who) returns (uint256 minted) {
            vm.prank(who);
            (uint256 o0, uint256 o1) = hook.withdraw(key, minted, 0, 0, who);
            uint160 p = oracle.price();
            uint256 vin = PriceMath.value(a0, a1, p);
            uint256 vout = PriceMath.value(o0, o1, p);
            if (vout > vin && vout - vin > ghostFreeLunch) ghostFreeLunch = vout - vin;
            calls["roundTrip"]++;
        } catch {}
    }

    /*//////////////////////////////////////////////////////////////
                             MARKET + TIME
    //////////////////////////////////////////////////////////////*/

    /// Arbitrage toward the oracle: lands within +/-40 ticks of it (inside the 50 bps deviation gate).
    function swapNear(int256 offset) external {
        _swapToTick(_oracleTick() + int24(bound(offset, -40, 40)));
        calls["swapNear"]++;
    }

    /// Mean-reverting flow around the oracle: fees without a net move, i.e. alpha for concentrated curators.
    function churn(uint256 rounds, uint256 width) external {
        _churn(bound(rounds, 2, 8), int24(int256(bound(width, 10, 120))));
        calls["churn"]++;
    }

    function _churn(uint256 rounds, int24 width) internal {
        int24 o = _oracleTick();
        for (uint256 i; i < rounds; ++i) {
            _swapToTick(i % 2 == 0 ? o + width : o - width);
        }
        _swapToTick(o);
    }

    /// A large move, often outside the gate and outside the narrow sleeves' ranges.
    function swapFar(int256 offset) external {
        _swapToTick(_oracleTick() + int24(bound(offset, -1500, 1500)));
        calls["swapFar"]++;
    }

    /// The oracle moves; it stays within +/-40 ticks of the pool so the gate opens often.
    function moveOracle(int256 offset) external {
        (, int24 tick,,) = pm.getSlot0(pid);
        int24 t = tick + int24(bound(offset, -40, 40));
        oracle.set(TickMath.getSqrtPriceAtTick(t));
        calls["moveOracle"]++;
    }

    function warp(uint256 dt) external {
        clock += bound(dt, 12, 2 hours);
        vm.warp(clock);
        calls["warp"]++;
    }

    /*//////////////////////////////////////////////////////////////
                               CURATORS
    //////////////////////////////////////////////////////////////*/

    /// A curator changes its strategy's output. Usually valid around the oracle; sometimes it breaks a guardrail.
    function setRange(uint256 which, int256 centre, uint256 halfWidth, bool withLimit) external {
        MockStrategy s = strategies[which % strategies.length];
        int24 o = _oracleTick();
        // one in eight may break a guardrail (and earn a strike); the rest are centred near the oracle
        int256 spread = halfWidth % 8 == 0 ? int256(1300) : int256(60);
        int24 c = _align(o + int24(bound(centre, -spread, spread)));
        int24 h = _align(int24(int256(bound(halfWidth, 60, 9000))));
        if (h == 0) h = 60;
        int24 bl = c - h;
        int24 bu = c + h;
        if (bl <= o && o < bu && bl > -887_000 && bu < 887_000) {
            int24 ll = bu;
            int24 lu = bu + 180;
            if (withLimit) s.set(bl, bu, ll, lu);
            else s.set(bl, bu, 0, 0);
        } else {
            s.set(bl, bu, 0, 0); // base misses the oracle: rejected by the guardrails on use
        }
        calls["setRange"]++;
    }

    /// INV-7: a successful rebalance loses at most maxValueLossBps of the sleeve's value at the oracle price.
    function rebalance(uint256 seed) external {
        uint8 n = ext.sleeveCount(pid);
        uint8 i = uint8(seed % n);
        uint160 p = oracle.price();
        (uint256 before,,) = ext.sleeveValueAt(pid, i, p);
        try hook.rebalanceSleeve(key, i) {
            (uint256 afterV,,) = ext.sleeveValueAt(pid, i, p);
            uint256 floorV = before * (10_000 - lens.poolConfig(pid).maxValueLossBps) / 10_000;
            if (afterV < floorV && floorV - afterV > ghostRebalanceLoss) ghostRebalanceLoss = floorV - afterV;
            calls["rebalance"]++;
        } catch {}
    }

    /// A depositor stakes part of its shares and enters a new strategy on probation (narrow or wide, around the
    /// oracle). It then paper-trades through a dust probe and may be promoted or retired at settlement.
    function registerProbation(uint256 seed, int256 centre, uint256 halfWidth) external {
        address who = _actor(seed);
        uint256 bal = _shares(who);
        if (bal < 100) return;
        MockStrategy s = new MockStrategy();
        int24 o = _oracleTick();
        int24 c = _align(o + int24(bound(centre, -300, 300)));
        int24 hw = _align(int24(int256(bound(halfWidth, 120, 3000))));
        if (c - hw > o) c = _align(o);
        if (c + hw <= o) c = _align(o);
        s.set(c - hw, c + hw, 0, 0);
        vm.prank(who);
        try ext.registerSleeve(key, s, 500, uint128(bal / 50)) {
            strategies.push(s); // setRange can steer it too (it may be promoted)
            calls["registerProbation"]++;
        } catch {}
    }

    /// Curators vote, ask to leave, and claim. Genesis curators are 0xB and 0xC; entrants are the actors.
    function curatorAction(uint256 seed, uint24 fee) external {
        uint8 n = ext.sleeveCount(pid);
        uint8 i = uint8(seed % n);
        address cur = lens.sleeve(pid, i).curator;
        uint256 what = (seed >> 16) % 8;
        vm.startPrank(cur);
        if (what < 3) {
            try ext.voteFee(key, i, uint24(bound(fee, 100, 10_000))) {
                calls["vote"]++;
            } catch {}
        } else if (what < 6) {
            try ext.claimCuratorFees(key, i) {
                calls["claimFees"]++;
            } catch {}
        } else if (what == 6) {
            if (i > 2) {
                try ext.requestCuratorExit(key, i) {
                    calls["exit"]++;
                } catch {}
            }
        } else {
            try ext.claimExit(key) {
                calls["claimExit"]++;
            } catch {}
        }
        vm.stopPrank();
    }

    /// Time for exit timelocks to open (the epoch engine just sees a long gap).
    function longWarp() external {
        clock += 7 days;
        vm.warp(clock);
    }

    /// INV-8: an outside LP can never add liquidity to a Darwin pool.
    function outsiderAdd(int256 centre) external {
        int24 c = _align(_oracleTick() + int24(bound(centre, -600, 600)));
        try outsider.add(key, c - 600, c + 600, 1e18) {
            ghostOutsiderAdded++;
        } catch {}
    }

    /*//////////////////////////////////////////////////////////////
                                 EPOCHS
    //////////////////////////////////////////////////////////////*/

    /// The keeper path: time reaches the epoch end, the price is arbitraged back toward the oracle, then the
    /// keeper settles and reallocates until done (each step through the same checked actions as below).
    function nextEpoch(int256 offset, uint256 stepsSeed) external {
        PoolState memory ps = lens.poolState(pid);
        if (ps.phase == Phase.Active && ps.endsAt + 1 > clock) clock = ps.endsAt + 1;
        clock += 6 minutes; // a full TWAP window at the arbitraged price
        // half the epochs are mean-reverting (alpha for concentrated sleeves), half just drift
        if (stepsSeed % 2 == 0) _churn(6, 60);
        _swapToTick(_oracleTick() + int24(bound(offset, -30, 30)));
        vm.warp(clock);
        this.settle();
        for (uint256 i; i < 8 && lens.poolState(pid).phase == Phase.Reallocating; ++i) {
            this.reallocate(stepsSeed >> (i * 8));
        }
        calls["nextEpoch"]++;
    }

    /// INV-4 and INV-9 at settlement.
    function settle() external {
        PoolState memory before = lens.poolState(pid);
        (uint256 escrow0, uint256 probation0) = _census();
        try hook.settleEpoch(key) {
            calls["settle"]++;
            _countOutcomes(before, escrow0, probation0);
            PoolState memory ps = lens.poolState(pid);
            if (ps.epochIndex != before.epochIndex || ps.phase != Phase.Reallocating) ghostEpochBreach++;
            if (++settlesPerEpoch[ps.epochIndex] > 1) ghostEpochBreach++;
            _checkWeights(ps);
        } catch {}
    }

    /// INV-3: a reallocation call moves value between sleeves and the buffer; it never loses it beyond rounding.
    ///        Measured on what the vault would actually pay out (composition at the pool price, valued at the oracle).
    function reallocate(uint256 stepsSeed) external {
        uint8 steps = uint8(bound(stepsSeed, 1, 16));
        uint256 navBefore = _payoutValue();
        PoolState memory before = lens.poolState(pid);
        try hook.reallocate(key, steps) {
            calls["reallocate"]++;
            PoolState memory ps = lens.poolState(pid);
            if (ps.totalShares != before.totalShares) ghostEpochBreach++;
            uint256 navAfter = _payoutValue();
            if (navAfter < navBefore) {
                uint256 drop = navBefore - navAfter;
                if (drop > maxReallocDrop) maxReallocDrop = drop;
                uint256 tol = _reallocTolerance(ps.sleeveCount);
                if (drop > tol && drop - tol > ghostReallocDrop) ghostReallocDrop = drop - tol;
            }
            if (ps.epochIndex < lastEpoch) ghostEpochBreach++;
            lastEpoch = ps.epochIndex;
        } catch {}
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev Escrow held across sleeves, and a bitmask of the sleeves on probation.
    function _census() internal view returns (uint256 escrow, uint256 probation) {
        uint8 n = ext.sleeveCount(pid);
        for (uint8 i; i < n; ++i) {
            Sleeve memory s = lens.sleeve(pid, i);
            escrow += uint256(s.escrowUnvested) + s.escrowVested;
            if (s.status == SleeveStatus.Probation) probation |= 1 << i;
        }
    }

    /// @dev What settlements did, so the run report shows the interesting paths were reached.
    function _countOutcomes(PoolState memory before, uint256 escrow0, uint256 probation0) internal {
        (uint256 escrow1,) = _census();
        if (escrow1 > escrow0) calls["feeAccrued"]++;
        if (escrow1 < escrow0) calls["escrowBurned"]++;
        for (uint8 i; i < before.sleeveCount; ++i) {
            if (probation0 & (1 << i) == 0) continue;
            SleeveStatus st = lens.sleeve(pid, i).status;
            if (st == SleeveStatus.Live) calls["promoted"]++;
            if (st == SleeveStatus.Retired) calls["probationEnded"]++;
        }
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function _withdrawChecked(address who, uint256 shares) internal {
        (uint160 sqrtPool,,,) = pm.getSlot0(pid);
        PoolState memory ps = lens.poolState(pid);
        uint256 supply = ps.totalShares;
        (uint256 t0, uint256 t1) = (ps.buffer0, ps.buffer1);
        uint256 nPos;
        for (uint8 i; i < ps.sleeveCount; ++i) {
            (, uint256 s0, uint256 s1) = ext.sleeveValueAt(pid, i, sqrtPool);
            t0 += s0;
            t1 += s1;
            nPos += lens.sleeve(pid, i).nPos;
        }
        int256[] memory scores = _scores(ps.sleeveCount);
        vm.prank(who);
        try hook.withdraw(key, shares, 0, 0, who) returns (uint256 o0, uint256 o1) {
            calls["withdraw"]++;
            _checkScores(scores);
            // pro-rata slice of each token's total; each position slice may round up by 1 wei against the view
            uint256 tol = nPos + 1;
            _fairness(o0, t0 * shares / supply, tol);
            _fairness(o1, t1 * shares / supply, tol);
        } catch {}
    }

    /// @dev Each live sleeve's running excess return (WAD) at the oracle; 0 for sleeves too small to measure.
    function _scores(uint8 n) internal view returns (int256[] memory r) {
        r = new int256[](n);
        uint160 p = oracle.price();
        for (uint8 i; i < n; ++i) {
            Sleeve memory s = lens.sleeve(pid, i);
            if (s.status != SleeveStatus.Live || s.startValue < 1e15) continue;
            (uint256 v,,) = ext.sleeveValueAt(pid, i, p);
            r[i] = (int256(v) - int256(PriceMath.value(s.hodl0, s.hodl1, p))) * 1e18 / int256(uint256(s.startValue));
        }
    }

    /// @dev A withdrawal leaves every return unchanged up to a few wei of rounding on the remaining capital.
    function _checkScores(int256[] memory before) internal {
        int256[] memory now_ = _scores(uint8(before.length));
        for (uint8 i; i < before.length; ++i) {
            if (now_[i] == 0 && lens.sleeve(pid, i).startValue < 1e15) continue;
            int256 d = now_[i] - before[i];
            if (d < 0) d = -d;
            if (d > 1e6 && uint256(d) > ghostScoreMoved) ghostScoreMoved = uint256(d);
        }
    }

    function _fairness(uint256 out, uint256 slice, uint256 tol) internal {
        if (out <= slice) return;
        uint256 over = out - slice;
        if (over > maxUnfairDust) maxUnfairDust = over;
        if (over > tol && over - tol > ghostUnfair) ghostUnfair = over - tol;
    }

    function _checkWeights(PoolState memory ps) internal {
        uint256 live;
        for (uint8 i; i < ps.sleeveCount; ++i) {
            if (lens.sleeve(pid, i).status == SleeveStatus.Live) live++;
        }
        uint256 floorShare = uint256(lens.poolConfig(pid).floorBps) * 1e14 / live;
        uint256 k = lens.poolConfig(pid).capacityMultiple;
        uint256 nav = ext.navAt(pid, ps.settleSqrtPriceX96);
        uint256 sum;
        bool anyCapped;
        for (uint8 i; i < ps.sleeveCount; ++i) {
            Sleeve memory s = lens.sleeve(pid, i);
            if (s.status != SleeveStatus.Live) {
                if (s.weightWad != 0) ghostWeightBreach++;
                continue;
            }
            sum += s.weightWad;
            // the hook's cap: k x stake value / NAV, with stake value through the virtual-share offset
            uint256 cap = WAD;
            if (s.stakeShares != 0) {
                uint256 stakeValue = uint256(s.stakeShares) * (nav + 1) / (ps.totalShares + 1e6);
                cap = stakeValue * k * WAD / nav;
                if (cap > WAD) cap = WAD;
            }
            // NAV here sums before valuing, the hook values per sleeve: allow 2 wei
            if (s.weightWad > cap + 2) ghostWeightBreach++;
            if (s.weightWad + 2 < (floorShare < cap ? floorShare : cap)) ghostWeightBreach++;
            if (s.weightWad + 2 >= cap && cap < WAD) anyCapped = true;
        }
        if (sum > WAD) ghostWeightBreach++;
        if (!anyCapped && sum != WAD) ghostWeightBreach++;
        if (lens.sleeve(pid, 0).weightWad == 0) ghostWeightBreach++;
    }

    /// What the vault would pay out if every share were burned now (composition at the pool price), at the oracle.
    function _payoutValue() internal view returns (uint256) {
        (uint160 sqrtPool,,,) = pm.getSlot0(pid);
        PoolState memory ps = lens.poolState(pid);
        (uint256 t0, uint256 t1) = (ps.buffer0, ps.buffer1);
        for (uint8 i; i < ps.sleeveCount; ++i) {
            (, uint256 s0, uint256 s1) = ext.sleeveValueAt(pid, i, sqrtPool);
            t0 += s0;
            t1 += s1;
        }
        return PriceMath.value(t0, t1, oracle.price());
    }

    /// Re-adding liquidity charges rounded-up amounts while the view rounds down: up to 1 wei of each token per
    /// position, and a sleeve holds at most 2 positions. Prices here stay near 1, so 1 wei of token0 is <= 2 wei of value.
    function _reallocTolerance(uint8 n) internal pure returns (uint256) {
        return uint256(n) * 2 * 3;
    }

    function _swapToTick(int24 t) internal {
        if (t < -880_000) t = -880_000;
        if (t > 880_000) t = 880_000;
        uint160 target = TickMath.getSqrtPriceAtTick(t);
        (uint160 cur,,,) = pm.getSlot0(pid);
        if (cur == target) return;
        try swapper.swap(
            key,
            SwapParams({zeroForOne: target < cur, amountSpecified: -int256(1e30), sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {}
            catch {}
    }

    function _oracleTick() internal view returns (int24) {
        return TickMath.getTickAtSqrtPrice(oracle.price());
    }

    function _align(int24 t) internal pure returns (int24) {
        int24 r = t % 60;
        return r < 0 ? t - r - 60 : t - r;
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _shares(address who) internal view returns (uint256) {
        return hook.balanceOf(who, hook.shareId(pid));
    }
}
