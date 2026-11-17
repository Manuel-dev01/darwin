// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FixedPoint96} from "@uniswap/v4-core/src/libraries/FixedPoint96.sol";

/// @title PriceMath
/// @notice Converts token0 amounts to token1 value at a sqrt price. Rounds down.
library PriceMath {
    error PriceDeviation(uint160 poolSqrtPriceX96, uint160 oracleSqrtPriceX96);

    /// @notice amount0 * (sqrtPriceX96 / 2^96)^2 with a single floor rounding.
    /// @dev Same approach as Uniswap's OracleLibrary: square in full precision, divide once.
    function token0InToken1(uint256 amount0, uint160 sqrtPriceX96) internal pure returns (uint256) {
        if (sqrtPriceX96 <= type(uint128).max) {
            uint256 ratioX192 = uint256(sqrtPriceX96) * sqrtPriceX96;
            return FullMath.mulDiv(amount0, ratioX192, 1 << 192);
        }
        uint256 ratioX128 = FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, 1 << 64);
        return FullMath.mulDiv(amount0, ratioX128, 1 << 128);
    }

    /// @notice Value of (amount0, amount1) in token1 raw units, rounded down.
    function value(uint256 amount0, uint256 amount1, uint160 sqrtPriceX96) internal pure returns (uint256) {
        return amount1 + token0InToken1(amount0, sqrtPriceX96);
    }

    /// @notice Reverts unless the price implied by `a` is within `maxDevBps` of the price implied by `b`.
    /// @dev Compares prices (squared ratio), not sqrt prices.
    function checkDeviation(uint160 a, uint160 b, uint16 maxDevBps) internal pure {
        uint256 r = FullMath.mulDiv(a, FixedPoint96.Q96, b); // sqrt ratio, Q96
        uint256 p = FullMath.mulDiv(r, r, FixedPoint96.Q96); // price ratio, Q96
        uint256 band = FullMath.mulDiv(FixedPoint96.Q96, maxDevBps, 10_000);
        if (p > FixedPoint96.Q96 + band || p + band < FixedPoint96.Q96) revert PriceDeviation(a, b);
    }
}
