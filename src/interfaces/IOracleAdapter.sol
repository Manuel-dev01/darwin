// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IOracleAdapter
/// @notice Price source used by Darwin for mark-to-oracle valuation of one pool's pair.
/// @dev Prices are token1 per token0 in raw (smallest-unit) terms, matching the pool's sqrtPriceX96 convention.
interface IOracleAdapter {
    error StaleOracle();

    /// @notice Oracle sqrt price (Q64.96) of token1 per token0 in raw units. Reverts `StaleOracle` if not fresh.
    function sqrtPriceX96() external view returns (uint160);

    /// @notice Whether the underlying feeds are fresh enough to use.
    function isFresh() external view returns (bool);
}
