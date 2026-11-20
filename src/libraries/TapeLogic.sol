// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {PoolConfig, Sleeve, SleeveStatus} from "../types/DarwinTypes.sol";
import {IDarwinEvents} from "../interfaces/IDarwinEvents.sol";
import {Tape} from "./Tape.sol";
import {PriceMath} from "./PriceMath.sol";

/// @title TapeLogic
/// @notice External (linked) library for the tape's cold paths: the oracle gate (spot and TWAP vs oracle), the TWAP
///         and volatility views, and the boundary sentinel's recompute. Runs by DELEGATECALL in the hook's context.
///         The two hot-path operations (`Tape.write` in beforeSwap, `Tape.crossed` in afterSwap) stay inline.
/// @dev Each entry point is one linked call site in the hook, so the functions take flags instead of being split.
library TapeLogic {
    using StateLibrary for IPoolManager;

    /// @notice TWAP window for the deposit and settlement gate.
    uint32 internal constant GATE_WINDOW = 5 minutes;

    /// @notice Fresh oracle price (reverts `StaleOracle` otherwise) with the pool's spot price within
    ///         `maxOracleDevBps` of it, and, if `withTwap`, the `GATE_WINDOW` TWAP within the same band.
    /// @dev The spot check stops a one-block push, which a TWAP alone would let through. The TWAP check stops a
    ///      fresh-but-lagging oracle: if the pool has traded away from the oracle for the whole window, the oracle is
    ///      behind the market, and pricing deposits or scores at it would be exploitable. Rebalances and reallocation
    ///      use spot only, so they can follow an oracle move without waiting for the TWAP to catch up.
    /// @return sqrtOracle the oracle sqrt price
    /// @return tick the pool's current tick
    function gate(IPoolManager pm, PoolId id, PoolConfig storage cfg, Tape.State storage t, bool withTwap)
        public
        view
        returns (uint160 sqrtOracle, int24 tick)
    {
        sqrtOracle = cfg.oracle.sqrtPriceX96();
        uint160 sqrtPool;
        (sqrtPool, tick,,) = pm.getSlot0(id);
        uint16 dev = cfg.maxOracleDevBps;
        PriceMath.checkDeviation(sqrtPool, sqrtOracle, dev);
        if (withTwap) {
            int24 twap = Tape.twapTick(t, uint32(block.timestamp), GATE_WINDOW, tick);
            PriceMath.checkDeviation(TickMath.getSqrtPriceAtTick(twap), sqrtOracle, dev);
        }
    }

    /// @notice `IDarwinTape` reads: the `window` TWAP tick (as a two's-complement word) or, if `sigma`, the realized
    ///         volatility in ticks.
    function read(IPoolManager pm, PoolId id, Tape.State storage t, uint32 window, bool sigma)
        public
        view
        returns (uint256)
    {
        (, int24 tick,,) = pm.getSlot0(id);
        uint32 time = uint32(block.timestamp);
        if (sigma) return Tape.sigmaTicks(t, time, window, tick);
        return uint256(int256(Tape.twapTick(t, time, window, tick)));
    }

    /// @notice Recompute the sentinel around the current tick from every live sleeve's position bounds. With
    ///         `announce` (afterSwap, only after `Tape.crossed`), first emit `SleeveOutOfRange` for each live sleeve
    ///         that owns a crossed boundary and whose base range no longer contains the tick.
    /// @dev The crossed boundaries lie between the old bracket and the tick: [upper, tick] on the way up,
    ///      (tick, lower] on the way down. A sleeve that was already out of range is not re-announced, and a sleeve
    ///      the tick moved into is not announced at all.
    function sentinel(
        IPoolManager pm,
        PoolId id,
        Tape.Sentinel storage sn,
        mapping(uint8 => Sleeve) storage sleeves,
        uint8 n,
        bool announce
    ) public {
        (, int24 tick,,) = pm.getSlot0(id);
        if (announce) _announce(id, sn, sleeves, n, tick);
        Tape.rearm(sn, tick, _boundaries(sleeves, n));
    }

    function _announce(
        PoolId id,
        Tape.Sentinel storage sn,
        mapping(uint8 => Sleeve) storage sleeves,
        uint8 n,
        int24 tick
    ) private {
        int24 lo;
        int24 hi;
        if (tick >= sn.upper) {
            lo = sn.upper;
            hi = tick;
        } else {
            lo = tick + 1;
            hi = sn.lower;
        }
        for (uint8 i; i < n; ++i) {
            Sleeve storage s = sleeves[i];
            if (s.status != SleeveStatus.Live || s.nPos == 0 || s.pos[0].liquidity == 0) continue;
            if (tick >= s.pos[0].tickLower && tick < s.pos[0].tickUpper) continue; // base still in range
            bool hit;
            for (uint256 j; j < s.nPos && !hit; ++j) {
                int24 a = s.pos[j].tickLower;
                int24 b = s.pos[j].tickUpper;
                hit = (a >= lo && a <= hi) || (b >= lo && b <= hi);
            }
            if (hit) emit IDarwinEvents.SleeveOutOfRange(id, i, tick);
        }
    }

    function _boundaries(mapping(uint8 => Sleeve) storage sleeves, uint8 n) private view returns (int24[] memory b) {
        b = new int24[](uint256(n) * 4);
        uint256 k;
        for (uint8 i; i < n; ++i) {
            Sleeve storage s = sleeves[i];
            if (s.status != SleeveStatus.Live) continue;
            for (uint256 j; j < s.nPos; ++j) {
                if (s.pos[j].liquidity == 0) continue;
                b[k++] = s.pos[j].tickLower;
                b[k++] = s.pos[j].tickUpper;
            }
        }
        assembly ("memory-safe") {
            mstore(b, k)
        }
    }
}
