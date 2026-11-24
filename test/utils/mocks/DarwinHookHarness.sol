// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";

import {DarwinHook} from "../../../src/DarwinHook.sol";
import {PoolState, Sleeve} from "../../../src/types/DarwinTypes.sol";

/// @notice Test-only: DarwinHook plus a ledger move from the buffer into a sleeve's idle claims.
/// @dev Stands in for `reallocate` (EpochModule) until it lands. Claims are untouched: this is a pure ledger entry,
///      exactly what reallocation does between sleeves.
contract DarwinHookHarness is DarwinHook {
    using PoolIdLibrary for PoolKey;

    constructor(IPoolManager pm, address owner_, address ext_) DarwinHook(pm, owner_, ext_) {}

    function harnessFundSleeve(PoolKey calldata key, uint8 sleeveId, uint128 a0, uint128 a1) external {
        PoolId id = key.toId();
        PoolState storage ps = _state[id];
        ps.buffer0 -= a0;
        ps.buffer1 -= a1;
        Sleeve storage s = _sleeves[id][sleeveId];
        s.idle0 += a0;
        s.idle1 += a1;
    }

    function harnessSetEpoch(PoolKey calldata key, uint32 index) external {
        _state[key.toId()].epochIndex = index;
    }

    function harnessSetStrikes(PoolKey calldata key, uint8 sleeveId, uint8 strikes) external {
        _sleeves[key.toId()][sleeveId].strikes = strikes;
    }

    function harnessSetSleeveCount(PoolKey calldata key, uint8 n) external {
        _state[key.toId()].sleeveCount = n;
    }

    function harnessSetStartValue(PoolKey calldata key, uint8 sleeveId, uint128 v) external {
        _sleeves[key.toId()][sleeveId].startValue = v;
    }

    function harnessSetLiveCount(PoolKey calldata key, uint8 n) external {
        _state[key.toId()].liveCount = n;
    }
}
