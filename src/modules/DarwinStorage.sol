// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/src/utils/CurrencySettler.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";

import {DarwinState} from "./DarwinState.sol";
import {TapeLogic} from "../libraries/TapeLogic.sol";

/// @title DarwinStorage
/// @notice The hook-side base: `DarwinState` plus `BaseHook` and the PoolManager helpers every hot-path module uses.
/// @dev `BaseHook` holds no storage (the PoolManager is immutable), so the layout is exactly `DarwinState`'s.
abstract contract DarwinStorage is BaseHook, DarwinState {
    using CurrencySettler for Currency;
    using TransientStateLibrary for IPoolManager;

    /// @dev Net-settle the hook's outstanding delta in `currency` using claims only: one mint or one burn.
    function _settleNetWithClaims(Currency currency) internal returns (int256 net) {
        net = poolManager.currencyDelta(address(this), currency);
        if (net < 0) currency.settle(poolManager, address(this), uint256(-net), true);
        else if (net > 0) currency.take(poolManager, address(this), uint256(net), true);
    }

    /// @dev Recompute the range sentinel; with `announce`, first emit `SleeveOutOfRange` for sleeves that left range.
    function _sentinelUpdate(PoolId id, bool announce) internal {
        TapeLogic.sentinel(poolManager, id, _sentinel[id], _sleeves[id], _state[id].sleeveCount, announce);
    }

    /// @dev Fresh oracle and spot within the deviation band; `withTwap` also gates the TWAP (deposits, settlement).
    function _gate(PoolId id, bool withTwap) internal view returns (uint160 sqrtOracle, int24 poolTick) {
        return TapeLogic.gate(poolManager, id, _config[id], _tape[id], withTwap);
    }
}
