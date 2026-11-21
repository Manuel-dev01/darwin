// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

import {PoolConfig, PoolState, Sleeve, SleeveStatus, Probe} from "../types/DarwinTypes.sol";
import {IDarwinStrategy} from "../interfaces/IDarwinStrategy.sol";
import {HedgeAllocator} from "./HedgeAllocator.sol";
import {SleeveLogic} from "./SleeveLogic.sol";
import {ProbationLogic} from "./ProbationLogic.sol";
import {MarkToOracle} from "./MarkToOracle.sol";
import {PriceMath} from "./PriceMath.sol";
import {ShareMath} from "./ShareMath.sol";

/// @notice Implemented by the hook: a strategy's guardrail-checked proposal, callable with try/catch.
interface IRangePreview {
    function previewRanges(PoolId id, uint8 sleeveId, uint160 sqrtOracle)
        external
        view
        returns (IDarwinStrategy.RangeProposal memory);
}

/// @title EpochLogic
/// @notice External (linked) library for the epoch engine: poke, score, Hedge weights, and the two-phase
///         reallocation. Runs by DELEGATECALL in the hook's context (`address(this)` is the hook).
/// @dev Reallocation is a cursor over 2n steps: steps [0, n) release value from over-target sleeves into the buffer,
///      steps [n, 2n) fund under-target sleeves from the buffer and re-place them at their strategy's ranges. Value
///      moves between sleeves and the buffer are ledger entries in exact claim units; only liquidity adds and removes
///      touch the PoolManager, and the caller net-settles them with one claim mint or burn per currency.
library EpochLogic {
    using SafeCastLib for uint256;

    /// @dev Sleeves within 10 bps of their target are left untouched (no churn for rounding noise).
    uint256 internal constant TOLERANCE_BPS = 10;
    uint256 internal constant WAD = 1e18;

    error NoLiveSleeves();

    /*//////////////////////////////////////////////////////////////
                                 SETTLE
    //////////////////////////////////////////////////////////////*/

    /// @notice Inside unlock: collect every position's fees into its sleeve's idle claims (zero-liquidity poke).
    function pokeAll(IPoolManager pm, PoolKey memory key, mapping(uint8 => Sleeve) storage sleeves, uint8 n) public {
        for (uint8 i; i < n; ++i) {
            Sleeve storage s = sleeves[i];
            uint256 f0;
            uint256 f1;
            for (uint256 j; j < s.nPos; ++j) {
                if (s.pos[j].liquidity == 0) continue;
                (BalanceDelta d,) = pm.modifyLiquidity(
                    key,
                    ModifyLiquidityParams({
                        tickLower: s.pos[j].tickLower,
                        tickUpper: s.pos[j].tickUpper,
                        liquidityDelta: 0,
                        salt: bytes32(uint256(i))
                    }),
                    ""
                );
                f0 += uint256(int256(d.amount0()));
                f1 += uint256(int256(d.amount1()));
            }
            if (f0 | f1 != 0) {
                s.idle0 = (uint256(s.idle0) + f0).toUint128();
                s.idle1 = (uint256(s.idle1) + f1).toUint128();
            }
        }
    }

    /// @notice Score every live sleeve against its epoch-start HODL basket, update Hedge weights, set targets.
    /// @dev r_i = (V1 - H1) / V0 where V1 is the sleeve value at the oracle price now, H1 the epoch-start basket
    ///      valued at the same price, V0 the epoch-start value. Capacity: a staked sleeve's weight is capped at
    ///      k x (value of its stake) / NAV; unstaked (genesis) sleeves are uncapped. The lowest-id live sleeve is the
    ///      passive expert (index 0 for the allocator).
    /// @return ids live sleeve ids, in allocator order
    /// @return weights new weights (WAD)
    /// @return returnsWad excess returns this epoch (WAD)
    /// @return nav NAV at the oracle price
    function scoreAndWeigh(
        IPoolManager pm,
        PoolId id,
        PoolState storage ps,
        PoolConfig storage cfg,
        mapping(uint8 => Sleeve) storage sleeves,
        mapping(uint8 => Probe) storage probes,
        uint160 sqrtOracle
    ) public returns (uint8[] memory ids, uint64[] memory weights, int256[] memory returnsWad, uint256 nav) {
        uint8 n = ps.sleeveCount;
        nav = PriceMath.value(ps.buffer0, ps.buffer1, sqrtOracle);
        uint256[] memory values = new uint256[](n);
        uint8 passiveId = type(uint8).max;
        for (uint8 i; i < n; ++i) {
            (uint256 a0, uint256 a1) = MarkToOracle.sleeveAt(pm, id, address(this), i, sqrtOracle, sleeves[i]);
            values[i] = PriceMath.value(a0, a1, sqrtOracle);
            nav += values[i];
            if (passiveId == type(uint8).max && sleeves[i].status == SleeveStatus.Live) passiveId = i;
        }
        if (passiveId == type(uint8).max) revert NoLiveSleeves();

        // probation and retirement first, so a promoted sleeve joins this epoch's weights at the floor share
        ProbationLogic.lifecycle(
            pm,
            id,
            ps,
            cfg,
            sleeves,
            probes,
            sqrtOracle,
            passiveId,
            _excessReturn(sleeves[passiveId], values[passiveId], sqrtOracle)
        );
        uint256 live;
        for (uint8 i; i < n; ++i) {
            if (sleeves[i].status == SleeveStatus.Live) live++;
        }

        ids = new uint8[](live);
        weights = new uint64[](live);
        returnsWad = new int256[](live);
        uint64[] memory caps = new uint64[](live);
        uint256 k;
        for (uint8 i; i < n; ++i) {
            Sleeve storage s = sleeves[i];
            if (s.status != SleeveStatus.Live) {
                s.targetValue = 0;
                s.weightWad = 0;
                continue;
            }
            ids[k] = i;
            weights[k] = s.weightWad;
            returnsWad[k] = _excessReturn(s, values[i], sqrtOracle);
            caps[k] = _cap(s, cfg.capacityMultiple, ps.totalShares, nav);
            s.cumAlphaWad += SafeCastLib.toInt128(returnsWad[k]);
            s.epochsScored++;
            k++;
        }

        uint64 unallocated;
        (weights, unallocated) = HedgeAllocator.update(
            weights,
            returnsWad,
            caps,
            HedgeAllocator.Params({etaWad: cfg.etaWad, rhoBps: cfg.rhoBps, floorBps: cfg.floorBps})
        );
        for (uint256 j; j < live; ++j) {
            Sleeve storage s = sleeves[ids[j]];
            s.weightWad = weights[j];
            s.targetValue = FullMath.mulDiv(nav, weights[j], WAD).toUint128();
        }
    }

    function _excessReturn(Sleeve storage s, uint256 v1, uint160 sqrtOracle) private view returns (int256) {
        if (s.startValue == 0) return 0;
        uint256 h1 = PriceMath.value(s.hodl0, s.hodl1, sqrtOracle);
        return (int256(v1) - int256(h1)) * int256(WAD) / int256(uint256(s.startValue));
    }

    function _cap(Sleeve storage s, uint16 k, uint256 supply, uint256 nav) private view returns (uint64) {
        if (s.stakeShares == 0 || nav == 0) return uint64(WAD);
        uint256 stakeValue = ShareMath.valueForShares(s.stakeShares, supply, nav);
        uint256 capWad = FullMath.mulDiv(stakeValue * k, WAD, nav);
        return capWad >= WAD ? uint64(WAD) : uint64(capWad);
    }

    /*//////////////////////////////////////////////////////////////
                               REALLOCATE
    //////////////////////////////////////////////////////////////*/

    /// @notice Inside unlock: run reallocation steps [from, to).
    function steps(
        IPoolManager pm,
        PoolKey memory key,
        PoolId id,
        PoolState storage ps,
        PoolConfig storage cfg,
        mapping(uint8 => Sleeve) storage sleeves,
        uint256 from,
        uint256 to,
        uint160 sqrtOracle,
        uint160 sqrtPool
    ) public {
        uint256 n = ps.sleeveCount;
        for (uint256 c = from; c < to; ++c) {
            uint8 i = uint8(c < n ? c : c - n);
            Sleeve storage s = sleeves[i];
            (uint256 a0, uint256 a1) = MarkToOracle.sleeveAt(pm, id, address(this), i, sqrtOracle, s);
            uint256 v = PriceMath.value(a0, a1, sqrtOracle);
            uint256 target = s.status == SleeveStatus.Live ? s.targetValue : 0;
            uint256 tol = FullMath.mulDiv(target, TOLERANCE_BPS, 10_000);
            if (c < n) {
                if (s.status == SleeveStatus.Probation) {
                    // probes are placed in the release phase, before any live sleeve is funded (the fund steps would
                    // otherwise leave no buffer for a moved probe's top-up)
                    ProbationLogic.place(pm, key, id, ps, s, i, sqrtOracle, sqrtPool);
                    continue;
                }
                if (v > target + tol) _release(pm, key, ps, s, i, v, target);
                else continue;
            } else {
                if (s.status != SleeveStatus.Live || v + tol >= target) continue;
                _fund(ps, s, target - v, sqrtOracle);
            }
            if (s.status == SleeveStatus.Live) _replace(pm, key, id, cfg, s, i, sqrtOracle, sqrtPool);
        }
    }

    /// @dev Remove all liquidity, then move the excess fraction of every token to the buffer.
    function _release(
        IPoolManager pm,
        PoolKey memory key,
        PoolState storage ps,
        Sleeve storage s,
        uint8 i,
        uint256 v,
        uint256 target
    ) private {
        SleeveLogic.removeAll(pm, key, s, bytes32(uint256(i)));
        uint256 excess = v - target;
        uint256 m0 = target == 0 ? s.idle0 : FullMath.mulDiv(s.idle0, excess, v);
        uint256 m1 = target == 0 ? s.idle1 : FullMath.mulDiv(s.idle1, excess, v);
        s.idle0 -= uint128(m0);
        s.idle1 -= uint128(m1);
        ps.buffer0 = (uint256(ps.buffer0) + m0).toUint128();
        ps.buffer1 = (uint256(ps.buffer1) + m1).toUint128();
    }

    /// @dev Move up to `deficit` of value from the buffer, in the buffer's own token mix.
    function _fund(PoolState storage ps, Sleeve storage s, uint256 deficit, uint160 sqrtOracle) private {
        uint256 b = PriceMath.value(ps.buffer0, ps.buffer1, sqrtOracle);
        if (b == 0) return;
        uint256 take = deficit < b ? deficit : b;
        uint256 m0 = FullMath.mulDiv(ps.buffer0, take, b);
        uint256 m1 = FullMath.mulDiv(ps.buffer1, take, b);
        ps.buffer0 -= uint128(m0);
        ps.buffer1 -= uint128(m1);
        s.idle0 = (uint256(s.idle0) + m0).toUint128();
        s.idle1 = (uint256(s.idle1) + m1).toUint128();
    }

    /// @dev Re-place a live sleeve at its strategy's ranges. A failing strategy (revert, gas, guardrail) leaves the
    ///      sleeve's capital idle and records a strike instead of blocking the epoch.
    function _replace(
        IPoolManager pm,
        PoolKey memory key,
        PoolId id,
        PoolConfig storage cfg,
        Sleeve storage s,
        uint8 i,
        uint160 sqrtOracle,
        uint160 sqrtPool
    ) private {
        try IRangePreview(address(this)).previewRanges(id, i, sqrtOracle) returns (
            IDarwinStrategy.RangeProposal memory r
        ) {
            SleeveLogic.rebalance(pm, key, s, bytes32(uint256(i)), r, sqrtPool, sqrtOracle, cfg.maxValueLossBps);
            s.lastRebalance = uint64(block.timestamp);
        } catch {
            SleeveLogic.removeAll(pm, key, s, bytes32(uint256(i)));
            if (s.strikes < type(uint8).max) s.strikes++;
        }
    }

    /// @notice Snapshot each live sleeve's epoch-start HODL basket (composition at the oracle price) and value, and open
    ///         each placed probe's virtual position over the same window.
    function snapshot(
        IPoolManager pm,
        PoolId id,
        PoolState storage ps,
        mapping(uint8 => Sleeve) storage sleeves,
        mapping(uint8 => Probe) storage probes,
        uint160 sqrtOracle
    ) public {
        uint8 n = ps.sleeveCount;
        for (uint8 i; i < n; ++i) {
            Sleeve storage s = sleeves[i];
            if (s.status == SleeveStatus.Probation) {
                if (s.nPos != 0) ProbationLogic.open(pm, id, s.pos[0], probes[i], sqrtOracle);
                continue;
            }
            if (s.status != SleeveStatus.Live) continue;
            (uint256 a0, uint256 a1) = MarkToOracle.sleeveAt(pm, id, address(this), i, sqrtOracle, s);
            s.hodl0 = a0.toUint128();
            s.hodl1 = a1.toUint128();
            s.startValue = PriceMath.value(a0, a1, sqrtOracle).toUint128();
        }
    }
}
