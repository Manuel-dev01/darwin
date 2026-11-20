// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolConfig, PoolState, Sleeve} from "../types/DarwinTypes.sol";

/// @notice The hook's raw read entrypoint.
interface IDarwinLensSource {
    function lensData(PoolId id, uint8 what, uint8 sleeveId) external view returns (bytes memory);
}

/// @title DarwinLens
/// @notice Typed read access to a DarwinHook's state for front ends, bots and tests. Stateless; deploy anywhere.
contract DarwinLens {
    IDarwinLensSource public immutable hook;

    constructor(address hook_) {
        hook = IDarwinLensSource(hook_);
    }

    function poolState(PoolId id) external view returns (PoolState memory) {
        return abi.decode(hook.lensData(id, 0, 0), (PoolState));
    }

    function poolConfig(PoolId id) external view returns (PoolConfig memory) {
        return abi.decode(hook.lensData(id, 1, 0), (PoolConfig));
    }

    function sleeve(PoolId id, uint8 sleeveId) external view returns (Sleeve memory) {
        return abi.decode(hook.lensData(id, 2, sleeveId), (Sleeve));
    }

    /// @notice ERC-6909 total supply of a pool's share id.
    function totalSupply(PoolId id) external view returns (uint256) {
        return abi.decode(hook.lensData(id, 0, 0), (PoolState)).totalShares;
    }
}
