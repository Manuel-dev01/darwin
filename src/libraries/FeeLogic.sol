// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

import {PoolState, Sleeve, ExitClaim} from "../types/DarwinTypes.sol";
import {IDarwinEvents} from "../interfaces/IDarwinEvents.sol";
import {ShareMath} from "./ShareMath.sol";

/// @title FeeLogic
/// @notice External (linked) library for curator economics: the alpha-only performance fee (high-water mark, vesting
///         escrow, clawback), departures, and the curators' vote on the pool fee.
/// @dev Fee = bps x max(0, V1 - max(H1, HWM)). Capital moves in and out of a sleeve at every reallocation, so the
///      high-water mark is kept per unit of capital: `unitWad` compounds V1 / V0, and the mark in value terms is
///      V0 x hwm / unitWad. Fees and clawbacks are vault shares held by the hook; every conversion rounds for the vault.
///      Vesting is one stream per sleeve: 1 / vestLeft of the unvested balance per epoch. A single fee vests linearly
///      over VEST_EPOCHS; a later one blends its remaining time in, weighted by shares, rounded up.
library FeeLogic {
    using SafeCastLib for uint256;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant BPS = 10_000;
    uint32 internal constant VEST_EPOCHS = 24;
    uint64 internal constant EXIT_DELAY = 7 days;
    uint256 internal constant MAX_UNIT = 1e30;

    /// @notice Settle one live sleeve's epoch: clawback on a loss, vest one step, then charge the fee on a new high.
    /// @param v1 sleeve value now at the oracle price
    /// @param h1 its epoch-start basket now at the oracle price
    /// @param nav payout NAV used to price shares (never below mark-to-oracle NAV, so a fee never over-mints)
    /// @return minted shares added to escrow
    /// @return burned shares clawed back
    function settle(PoolState storage ps, Sleeve storage s, PoolId id, uint8 i, uint256 v1, uint256 h1, uint256 nav)
        public
        returns (uint256 minted, uint256 burned)
    {
        uint256 v0 = s.startValue;
        uint256 bps = s.perfFeeBps;
        if (v0 != 0 && v1 < h1 && s.escrowUnvested != 0) {
            uint256 loss = (h1 - v1) * bps / BPS;
            burned = FullMath.mulDivRoundingUp(loss, ps.totalShares + ShareMath.VIRTUAL_SHARES, nav + 1);
            if (burned > s.escrowUnvested) burned = s.escrowUnvested;
            if (burned != 0) {
                s.escrowUnvested -= uint128(burned);
                ps.totalShares -= burned;
                emit IDarwinEvents.PerfFeeClawedBack(id, i, ps.epochIndex, h1 - v1, burned);
            }
        }
        _vest(s);
        if (v0 == 0) return (0, burned);

        uint256 j0 = s.unitWad == 0 ? WAD : s.unitWad;
        uint256 hwm = s.hwm == 0 ? WAD : s.hwm;
        uint256 mark = FullMath.mulDivRoundingUp(v0, hwm, j0);
        if (h1 > mark) mark = h1;
        if (v1 > mark) {
            uint256 fee = (v1 - mark) * bps / BPS;
            minted = FullMath.mulDiv(fee, ps.totalShares + ShareMath.VIRTUAL_SHARES, nav + 1);
            if (minted != 0) {
                _escrow(s, minted);
                ps.totalShares += minted;
                emit IDarwinEvents.PerfFeeAccrued(id, i, ps.epochIndex, fee, minted);
            }
        }
        uint256 j1 = FullMath.mulDiv(j0, v1, v0);
        if (j1 > MAX_UNIT) j1 = MAX_UNIT;
        if (j1 == 0) j1 = 1;
        s.unitWad = uint128(j1);
        s.hwm = uint128(j1 > hwm ? j1 : hwm);
    }

    /// @dev One epoch of vesting: 1 / vestLeft of what is left, everything on the last step.
    function _vest(Sleeve storage s) private {
        uint256 left = s.vestLeft;
        if (left == 0) return;
        uint128 step = uint128(s.escrowUnvested / left);
        s.escrowUnvested -= step;
        s.escrowVested += step;
        s.vestLeft = uint32(left - 1);
    }

    /// @dev Add shares that vest over VEST_EPOCHS, blending the remaining time (share-weighted, rounded up).
    function _escrow(Sleeve storage s, uint256 shares) private {
        uint256 u = s.escrowUnvested;
        uint256 total = u + shares;
        s.vestLeft = uint32((u * s.vestLeft + shares * VEST_EPOCHS + total - 1) / total);
        s.escrowUnvested = total.toUint128();
    }

    /// @notice A sleeve leaves: unvested fees are burned; stake and vested fees go to the curator's timelocked claim.
    /// @return burned forfeited shares
    function depart(
        PoolState storage ps,
        Sleeve storage s,
        mapping(address => ExitClaim) storage exits,
        PoolId id,
        uint8 i
    ) public returns (uint256 burned) {
        burned = s.escrowUnvested;
        if (burned != 0) {
            ps.totalShares -= burned;
            emit IDarwinEvents.PerfFeeClawedBack(id, i, ps.epochIndex, 0, burned);
        }
        uint256 owed = uint256(s.stakeShares) + s.escrowVested;
        s.escrowUnvested = 0;
        s.escrowVested = 0;
        s.vestLeft = 0;
        s.stakeShares = 0;
        if (owed == 0) return burned;
        ExitClaim storage c = exits[s.curator];
        c.shares = (c.shares + owed).toUint128();
        c.unlockAt = uint64(block.timestamp) + EXIT_DELAY;
        emit IDarwinEvents.ExitCredited(id, s.curator, owed, c.unlockAt);
    }

    /// @notice Capital-weighted median of the live curators' votes. No vote counts as the current fee, so a minority
    ///         cannot move it. Votes are clamped to [minFee, maxFee].
    function medianFee(
        mapping(uint8 => Sleeve) storage sleeves,
        uint8[] memory ids,
        uint64[] memory weights,
        uint24 current,
        uint24 minFee,
        uint24 maxFee
    ) public view returns (uint24) {
        uint256 n = ids.length;
        uint24[] memory fees = new uint24[](n);
        uint256[] memory w = new uint256[](n);
        uint256 total;
        for (uint256 a; a < n; ++a) {
            uint24 f = sleeves[ids[a]].feeVote;
            if (f == 0) f = current;
            if (f < minFee) f = minFee;
            if (f > maxFee) f = maxFee;
            uint256 b = a; // insertion sort, n <= 8
            for (; b > 0 && fees[b - 1] > f; --b) {
                fees[b] = fees[b - 1];
                w[b] = w[b - 1];
            }
            fees[b] = f;
            w[b] = weights[a];
            total += weights[a];
        }
        uint256 acc;
        for (uint256 a; a < n; ++a) {
            acc += w[a];
            if (acc * 2 >= total) return fees[a];
        }
        return current;
    }
}
