// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

/// @title ShareMath
/// @notice Virtual-offset share accounting. Every function rounds toward the vault.
/// @dev Value is measured in token1 raw units at the oracle price. The virtual offset (10^6 shares, 1 value unit)
///      makes the first-depositor inflation attack uneconomic and means no ratio is ever taken over a zero supply.
library ShareMath {
    uint256 internal constant VIRTUAL_SHARES = 1e6;
    uint256 internal constant VIRTUAL_VALUE = 1;

    /// @notice Shares minted for a deposit worth `value`, given current `supply` and `nav`. Rounds down.
    function sharesForValue(uint256 value, uint256 supply, uint256 nav) internal pure returns (uint256) {
        return FullMath.mulDiv(value, supply + VIRTUAL_SHARES, nav + VIRTUAL_VALUE);
    }

    /// @notice The `shares / (supply + virtual)` slice of `amount`. Rounds down.
    /// @dev Used for every component of an in-kind withdrawal: buffer, idle claims, liquidity and fees.
    function portion(uint256 amount, uint256 shares, uint256 supply) internal pure returns (uint256) {
        return FullMath.mulDiv(amount, shares, supply + VIRTUAL_SHARES);
    }

    /// @notice Value attributable to `shares`. Rounds down. Informational (quotes, UI).
    function valueForShares(uint256 shares, uint256 supply, uint256 nav) internal pure returns (uint256) {
        return FullMath.mulDiv(shares, nav + VIRTUAL_VALUE, supply + VIRTUAL_SHARES);
    }
}
