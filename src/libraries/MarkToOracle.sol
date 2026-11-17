// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {PositionRef} from "../types/DarwinTypes.sol";

/// @title MarkToOracle
/// @notice Position composition at an arbitrary (oracle) sqrt price, independent of the pool's current price.
/// @dev Because composition is computed at the oracle price, pushing the pool price cannot change a valuation.
///      Uncollected fees are added by the epoch module (D4); this library covers principal.
library MarkToOracle {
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
}
