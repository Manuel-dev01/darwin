// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IDarwinAutomation} from "../interfaces/IDarwinAutomation.sol";

/// @title IDarwinKeeperTarget
/// @notice The slice of DarwinHook the callback receiver uses: the permissionless automation entrypoints plus the
///         two scalar views needed to find live sleeves.
interface IDarwinKeeperTarget is IDarwinAutomation {
    /// @notice Number of sleeves ever registered in the pool. Sleeve ids run from 0 to `sleeveCount(id) - 1`.
    function sleeveCount(PoolId id) external view returns (uint8);

    /// @notice A sleeve's `SleeveStatus` as uint8: 0 None, 1 Probation, 2 Live, 3 Retired.
    function sleeveStatus(PoolId id, uint8 sleeveId) external view returns (uint8);
}
