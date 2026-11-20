// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IDarwinKeeperTarget} from "../../../src/reactive/IDarwinKeeperTarget.sol";

/// @notice Records the automation calls a keeper makes and can be told to revert. Serves `sleeveCount` /
///         `sleeveStatus` with a settable count and per-sleeve status (0 None, 1 Probation, 2 Live, 3 Retired).
contract MockReactiveHook is IDarwinKeeperTarget {
    error MockRevert();

    uint256 public settleCalls;
    uint256 public reallocateCalls;
    uint8 public lastMaxSteps;
    bytes32 public lastKeyId;
    uint8[] internal _rebalanced;

    bool public revertSettle;
    bool public revertReallocate;
    bool public revertViews;
    mapping(uint8 => bool) public revertRebalance;

    uint8 internal _sleeveCount;
    mapping(uint8 => uint8) public statusOf;

    function setRevertSettle(bool v) external {
        revertSettle = v;
    }

    function setRevertReallocate(bool v) external {
        revertReallocate = v;
    }

    function setRevertRebalance(uint8 sleeveId, bool v) external {
        revertRebalance[sleeveId] = v;
    }

    function setRevertViews(bool v) external {
        revertViews = v;
    }

    function setSleeves(uint8[] calldata statuses) external {
        _sleeveCount = uint8(statuses.length);
        for (uint8 i; i < statuses.length; ++i) {
            statusOf[i] = statuses[i];
        }
    }

    function settleEpoch(PoolKey calldata key) external {
        if (revertSettle) revert MockRevert();
        lastKeyId = PoolId.unwrap(key.toId());
        ++settleCalls;
    }

    function reallocate(PoolKey calldata key, uint8 maxSteps) external returns (bool done) {
        if (revertReallocate) revert MockRevert();
        lastKeyId = PoolId.unwrap(key.toId());
        lastMaxSteps = maxSteps;
        ++reallocateCalls;
        return false;
    }

    function rebalanceSleeve(PoolKey calldata key, uint8 sleeveId) external {
        if (revertRebalance[sleeveId]) revert MockRevert();
        lastKeyId = PoolId.unwrap(key.toId());
        _rebalanced.push(sleeveId);
    }

    function rebalanced() external view returns (uint8[] memory) {
        return _rebalanced;
    }

    function sleeveCount(PoolId) external view returns (uint8) {
        if (revertViews) revert MockRevert();
        return _sleeveCount;
    }

    function sleeveStatus(PoolId, uint8 sleeveId) external view returns (uint8) {
        if (revertViews) revert MockRevert();
        return statusOf[sleeveId];
    }
}
