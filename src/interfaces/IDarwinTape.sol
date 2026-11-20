// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @title IDarwinTape
/// @notice Read access to a pool's on-chain tape, for strategies that react to realized volatility or trend.
interface IDarwinTape {
    /// @notice Time-weighted average tick over the last `window` seconds (clamped to the oldest observation).
    function twapTick(PoolId poolId, uint32 window) external view returns (int24);

    /// @notice Realized volatility over the last `window` seconds, in ticks (~bps): sqrt(sum of squared tick moves).
    function sigmaTicks(PoolId poolId, uint32 window) external view returns (uint256);
}
