// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import {PositionRef, Sleeve} from "../types/DarwinTypes.sol";

/// @title MarkToOracle
/// @notice Position composition at an arbitrary (oracle) sqrt price, independent of the pool's current price.
/// @dev Because composition is computed at the oracle price from liquidity alone, pushing the pool price cannot change
///      a principal valuation. Uncollected fees are read exactly from the PoolManager's fee growth; they only grow when
///      swappers pay fees, so manipulation can only ever add real revenue, never move a score down or up artificially.
library MarkToOracle {
    using StateLibrary for IPoolManager;

    /// @notice Token amounts of `liquidity` over [tickLower, tickUpper) if the price were `sqrtPriceX96`. Rounds down.
    function amountsAt(uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        pure
        returns (uint256 amount0, uint256 amount1)
    {
        if (liquidity == 0) return (0, 0);
        uint160 sa = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sb = TickMath.getSqrtPriceAtTick(tickUpper);
        if (sqrtPriceX96 <= sa) {
            amount0 = SqrtPriceMath.getAmount0Delta(sa, sb, liquidity, false);
        } else if (sqrtPriceX96 < sb) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtPriceX96, sb, liquidity, false);
            amount1 = SqrtPriceMath.getAmount1Delta(sa, sqrtPriceX96, liquidity, false);
        } else {
            amount1 = SqrtPriceMath.getAmount1Delta(sa, sb, liquidity, false);
        }
    }

    /// @notice Sum of principal amounts over a sleeve's positions at `sqrtPriceX96`.
    function positionsAt(uint160 sqrtPriceX96, PositionRef[2] storage pos, uint8 nPos)
        internal
        view
        returns (uint256 amount0, uint256 amount1)
    {
        for (uint256 i; i < nPos; ++i) {
            (uint256 a0, uint256 a1) = amountsAt(sqrtPriceX96, pos[i].tickLower, pos[i].tickUpper, pos[i].liquidity);
            amount0 += a0;
            amount1 += a1;
        }
    }

    /// @notice Fees owed to one position, exactly as the PoolManager would pay them on the next modifyLiquidity.
    /// @dev fee growth is a wrapping counter (v4 semantics), hence the unchecked subtraction.
    function feesOwed(IPoolManager pm, PoolId id, address owner, bytes32 salt, PositionRef storage p)
        internal
        view
        returns (uint256 fee0, uint256 fee1)
    {
        if (p.liquidity == 0) return (0, 0);
        (uint128 l, uint256 last0, uint256 last1) = pm.getPositionInfo(id, owner, p.tickLower, p.tickUpper, salt);
        (uint256 g0, uint256 g1) = pm.getFeeGrowthInside(id, p.tickLower, p.tickUpper);
        unchecked {
            fee0 = FullMath.mulDiv(l, g0 - last0, FixedPoint128.Q128);
            fee1 = FullMath.mulDiv(l, g1 - last1, FixedPoint128.Q128);
        }
    }

    /// @notice A sleeve's full holdings at `sqrtPriceX96`: idle claims + position principal + uncollected fees.
    function sleeveAt(IPoolManager pm, PoolId id, address owner, uint8 sleeveId, uint160 sqrtPriceX96, Sleeve storage s)
        internal
        view
        returns (uint256 amount0, uint256 amount1)
    {
        amount0 = s.idle0;
        amount1 = s.idle1;
        bytes32 salt = bytes32(uint256(sleeveId));
        for (uint256 i; i < s.nPos; ++i) {
            PositionRef storage p = s.pos[i];
            (uint256 a0, uint256 a1) = amountsAt(sqrtPriceX96, p.tickLower, p.tickUpper, p.liquidity);
            (uint256 f0, uint256 f1) = feesOwed(pm, id, owner, salt, p);
            amount0 += a0 + f0;
            amount1 += a1 + f1;
        }
    }
}
