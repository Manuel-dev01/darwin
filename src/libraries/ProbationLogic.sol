// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

import {PoolConfig, PoolState, Sleeve, SleeveStatus, Probe, PositionRef, ExitClaim} from "../types/DarwinTypes.sol";
import {IDarwinStrategy} from "../interfaces/IDarwinStrategy.sol";
import {IDarwinEvents} from "../interfaces/IDarwinEvents.sol";
import {IRangePreview} from "./EpochLogic.sol";
import {HedgeAllocator} from "./HedgeAllocator.sol";
import {FeeLogic} from "./FeeLogic.sol";
import {SleeveLogic} from "./SleeveLogic.sol";
import {MarkToOracle} from "./MarkToOracle.sol";
import {PriceMath} from "./PriceMath.sol";

/// @title ProbationLogic
/// @notice External (linked) library for paper-trading probation: dust probes, virtual scoring, promotion, retirement.
///         Runs by DELEGATECALL in the hook's context, called from EpochLogic.
/// @dev A probation sleeve receives no LP capital. At each reallocation it gets a *probe*: a real position of
///      `PROBE_LIQUIDITY` (dust, funded from the buffer in claims) at its strategy's base range. The dust keeps both
///      ticks initialized, so `getFeeGrowthInside` over that range is exact for the whole epoch. At settlement the
///      fee growth is applied to `virtualL`, and the virtual position is marked to oracle against its own epoch-start
///      basket: the same r = (V1 - H1) / V0 live sleeves get.
///
///      Sizing: r is scale-invariant, so `virtualL` only has to be large enough for precision and small next to the
///      liquidity it trades against. A virtual position does not dilute the fee growth it earns, so it overestimates a
///      real one of the same size by about L_virtual / L_inRange (0.77% at 1%; spike S3). `virtualL` is therefore
///      `PROBE_VIRTUAL_BPS` (0.5%) of the active liquidity at placement, which bounds that error near 0.4% whatever the
///      range width. (Sizing by NAV instead would make a narrow probe larger than the whole in-range book.)
///      Promotion applies a further 20% haircut, always toward minus infinity (x 0.8 on gains, x 1.2 on losses),
///      before comparing with the passive expert.
library ProbationLogic {
    using SafeCastLib for uint256;
    using StateLibrary for IPoolManager;

    /// @notice Real liquidity of a probe: enough to initialize the range's ticks, worth a few wei.
    uint128 internal constant PROBE_LIQUIDITY = 1e4;
    /// @notice Virtual liquidity of a probe, as a share of the active liquidity at placement: 0.5%.
    uint256 internal constant PROBE_VIRTUAL_BPS = 50;
    /// @notice Below this the virtual position is too small to score precisely; the epoch is skipped.
    uint256 internal constant MIN_VIRTUAL_L = 1e9;
    /// @notice Strikes (strategy faults at placement) that retire a sleeve.
    uint8 internal constant MAX_STRIKES = 3;
    uint8 internal constant RETIRED_STRIKES = 1;
    uint8 internal constant RETIRED_EXPIRED = 2;
    uint8 internal constant RETIRED_EXIT = 3;
    uint256 internal constant WAD = 1e18;

    /*//////////////////////////////////////////////////////////////
                            SETTLE: LIFECYCLE
    //////////////////////////////////////////////////////////////*/

    /// @notice What `lifecycle` needs from settlement.
    struct Ctx {
        uint160 sqrtOracle;
        uint8 passiveId; // the passive expert (lowest-id live sleeve)
        int256 passiveRWad; // its raw excess return this epoch
    }

    /// @notice At settlement, before the Hedge update: retire live sleeves with too many strikes or a pending exit
    ///         (never the passive expert), score every probe, then promote or retire each probation sleeve.
    /// @return burned unvested fee shares forfeited by departing sleeves
    function lifecycle(
        IPoolManager pm,
        PoolId id,
        PoolState storage ps,
        PoolConfig storage cfg,
        mapping(uint8 => Sleeve) storage sleeves,
        mapping(uint8 => Probe) storage probes,
        mapping(address => ExitClaim) storage exits,
        Ctx memory ctx
    ) public returns (uint256 burned) {
        uint8 n = ps.sleeveCount;
        int256 passiveR = HedgeAllocator.scaledReward(ctx.passiveRWad, cfg.rhoBps);
        for (uint8 i; i < n; ++i) {
            Sleeve storage s = sleeves[i];
            if (s.status == SleeveStatus.Live) {
                if (i == ctx.passiveId) continue;
                if (s.strikes >= MAX_STRIKES) burned += _retire(id, ps, s, exits, i, RETIRED_STRIKES);
                else if (s.exiting) burned += _retire(id, ps, s, exits, i, RETIRED_EXIT);
                continue;
            }
            if (s.status != SleeveStatus.Probation) continue;

            Probe storage pr = probes[i];
            if (pr.virtualL != 0) {
                _score(pm, id, s.pos[0], pr, i, ps.epochIndex, ctx.sqrtOracle, passiveR, cfg.rhoBps);
            }
            pr.virtualL = 0;

            if (s.strikes >= MAX_STRIKES) {
                burned += _retire(id, ps, s, exits, i, RETIRED_STRIKES);
            } else if (s.exiting) {
                burned += _retire(id, ps, s, exits, i, RETIRED_EXIT);
            } else if (
                s.strikes == 0 && pr.epochs >= cfg.probationEpochs && passes(pr.cumVirtualWad, pr.cumPassiveWad)
                    && ps.liveCount < cfg.maxLive
            ) {
                // joins this epoch's Hedge update with weight 0, i.e. at the floor share; startValue is 0, so its
                // first live return counts from the snapshot at the end of this reallocation
                s.status = SleeveStatus.Live;
                ps.probationCount--;
                ps.liveCount++;
                emit IDarwinEvents.SleevePromoted(id, i, ps.epochIndex);
            } else if (pr.epochs >= uint256(cfg.probationEpochs) * 2) {
                burned += _retire(id, ps, s, exits, i, RETIRED_EXPIRED);
            }
        }
    }

    /// @notice Promotion test: the haircut virtual reward beats the passive expert over the same epochs.
    function passes(int256 cumVirtualWad, int256 cumPassiveWad) internal pure returns (bool) {
        int256 abs = cumVirtualWad < 0 ? -cumVirtualWad : cumVirtualWad;
        return cumVirtualWad - abs / 5 > cumPassiveWad;
    }

    function _retire(
        PoolId id,
        PoolState storage ps,
        Sleeve storage s,
        mapping(address => ExitClaim) storage exits,
        uint8 i,
        uint8 reason
    ) private returns (uint256 burned) {
        if (s.status == SleeveStatus.Live) ps.liveCount--;
        else ps.probationCount--;
        s.status = SleeveStatus.Retired;
        burned = FeeLogic.depart(ps, s, exits, id, i);
        emit IDarwinEvents.SleeveRetired(id, i, ps.epochIndex, reason);
    }

    /// @dev Score one probe epoch: update the running reward sums and emit the record.
    function _score(
        IPoolManager pm,
        PoolId id,
        PositionRef storage p,
        Probe storage pr,
        uint8 i,
        uint32 epoch,
        uint160 sqrtOracle,
        int256 passiveR,
        uint32 rhoBps
    ) private {
        int256 r = virtualReturn(pm, id, p, pr, sqrtOracle);
        int256 cumV = pr.cumVirtualWad + HedgeAllocator.scaledReward(r, rhoBps);
        int256 cumP = pr.cumPassiveWad + passiveR;
        pr.cumVirtualWad = int96(cumV); // |r~| <= 1e18 per epoch, so 2^95 holds ~4e10 epochs
        pr.cumPassiveWad = int96(cumP);
        uint16 epochs = pr.epochs + 1;
        pr.epochs = epochs;
        emit IDarwinEvents.ProbationScored(id, i, epoch, r, cumV, cumP, epochs);
    }

    /// @notice A probe's virtual excess return so far this epoch, exactly like a live sleeve's: r = (V1 - H1) / V0 at
    ///         the oracle price, with V1 = virtual principal now + virtual fees (virtualL x fee growth inside since the
    ///         virtual position opened).
    function virtualReturn(IPoolManager pm, PoolId id, PositionRef storage p, Probe storage pr, uint160 sqrtOracle)
        internal
        view
        returns (int256)
    {
        uint256 start = pr.startValue;
        if (start == 0) return 0;
        uint256 vL = pr.virtualL;
        uint256 f0;
        uint256 f1;
        {
            (uint256 g0, uint256 g1) = pm.getFeeGrowthInside(id, p.tickLower, p.tickUpper);
            unchecked {
                // fee growth is a wrapping counter (v4 semantics)
                f0 = FullMath.mulDiv(vL, g0 - pr.fg0Start, FixedPoint128.Q128);
                f1 = FullMath.mulDiv(vL, g1 - pr.fg1Start, FixedPoint128.Q128);
            }
        }
        (uint256 a0, uint256 a1) = MarkToOracle.amountsAt(sqrtOracle, p.tickLower, p.tickUpper, uint128(vL));
        int256 v1 = int256(PriceMath.value(a0 + f0, a1 + f1, sqrtOracle));
        int256 h1 = int256(PriceMath.value(pr.hodl0, pr.hodl1, sqrtOracle));
        return (v1 - h1) * int256(WAD) / int256(start);
    }

    /*//////////////////////////////////////////////////////////////
                          REALLOCATE: PLACEMENT
    //////////////////////////////////////////////////////////////*/

    /// @notice Inside unlock, at a probation sleeve's step in the release phase: keep or move its dust probe to the
    ///         strategy's current base range (`open` adds the virtual position at the end of reallocation).
    /// @dev An unchanged range keeps the probe where it is: no remove/add round trip, which would lose a wei per token
    ///      to rounding each epoch. A moved probe is removed into the sleeve's idle claims and re-added from them, with
    ///      any shortfall topped up from the buffer. The dust stays with the sleeve (it returns to the buffer only on
    ///      retirement). A failing strategy is a strike and the old probe stays; a buffer too empty for a top-up
    ///      leaves the sleeve without a probe this epoch (no strike). Never reverts, so it cannot stall reallocation.
    function place(
        IPoolManager pm,
        PoolKey memory key,
        PoolId id,
        PoolState storage ps,
        Sleeve storage s,
        uint8 i,
        uint160 sqrtOracle,
        uint160 sqrtPool
    ) public {
        IDarwinStrategy.RangeProposal memory r;
        try IRangePreview(address(this)).previewRanges(id, i, sqrtOracle) returns (
            IDarwinStrategy.RangeProposal memory r_
        ) {
            r = r_;
        } catch {
            if (s.strikes < type(uint8).max) s.strikes++;
            return;
        }
        if (s.nPos == 1 && s.pos[0].tickLower == r.baseLower && s.pos[0].tickUpper == r.baseUpper) return;

        bytes32 salt = bytes32(uint256(i));
        SleeveLogic.removeAll(pm, key, s, salt);

        // the add charges at most the rounded-down amounts + 1 wei per token
        (uint256 need0, uint256 need1) = MarkToOracle.amountsAt(sqrtPool, r.baseLower, r.baseUpper, PROBE_LIQUIDITY);
        need0 += 1;
        need1 += 1;
        uint256 d0 = need0 > s.idle0 ? need0 - s.idle0 : 0;
        uint256 d1 = need1 > s.idle1 ? need1 - s.idle1 : 0;
        if (d0 > ps.buffer0 || d1 > ps.buffer1) return;
        ps.buffer0 -= uint128(d0);
        ps.buffer1 -= uint128(d1);
        s.idle0 += uint128(d0);
        s.idle1 += uint128(d1);

        (BalanceDelta d,) = pm.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: r.baseLower,
                tickUpper: r.baseUpper,
                liquidityDelta: int256(uint256(PROBE_LIQUIDITY)),
                salt: salt
            }),
            ""
        );
        s.idle0 -= uint128(uint256(-int256(d.amount0())));
        s.idle1 -= uint128(uint256(-int256(d.amount1())));
        s.pos[0] = PositionRef({tickLower: r.baseLower, tickUpper: r.baseUpper, liquidity: PROBE_LIQUIDITY});
        s.nPos = 1;
    }

    /// @notice At the end of reallocation, alongside the live sleeves' epoch-start snapshot: open the virtual position
    ///         over the probe's range, sized against the liquidity now in place, with its own basket at the oracle.
    ///         Probation and live sleeves are therefore scored over exactly the same window.
    function open(IPoolManager pm, PoolId id, PositionRef storage p, Probe storage pr, uint160 sqrtOracle) public {
        uint256 vL = uint256(pm.getLiquidity(id)) * PROBE_VIRTUAL_BPS / 10_000;
        if (vL < MIN_VIRTUAL_L) return; // too thin a book to score precisely: this epoch is skipped
        (uint256 h0, uint256 h1) = MarkToOracle.amountsAt(sqrtOracle, p.tickLower, p.tickUpper, uint128(vL));
        (uint256 g0, uint256 g1) = pm.getFeeGrowthInside(id, p.tickLower, p.tickUpper);
        pr.virtualL = uint128(vL);
        pr.fg0Start = g0;
        pr.fg1Start = g1;
        pr.hodl0 = h0.toUint128();
        pr.hodl1 = h1.toUint128();
        pr.startValue = PriceMath.value(h0, h1, sqrtOracle).toUint128();
    }
}
