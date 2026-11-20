// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/src/utils/CurrencySettler.sol";
import {ERC6909} from "@uniswap/v4-core/src/ERC6909.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {Ownable} from "solady/auth/Ownable.sol";
import {ReentrancyGuardTransient} from "solady/utils/ReentrancyGuardTransient.sol";

import {PoolConfig, PoolState, Sleeve} from "../types/DarwinTypes.sol";
import {IDarwinEvents} from "../interfaces/IDarwinEvents.sol";
import {Tape} from "../libraries/Tape.sol";
import {TapeLogic} from "../libraries/TapeLogic.sol";

/// @title DarwinStorage
/// @notice State, errors, events and settlement helpers shared by every Darwin module.
/// @dev All modules inherit this, so the hook is the single owner of every position and every claim balance.
abstract contract DarwinStorage is BaseHook, ERC6909, Ownable, ReentrancyGuardTransient, IDarwinEvents {
    using CurrencySettler for Currency;
    using TransientStateLibrary for IPoolManager;

    /*//////////////////////////////////////////////////////////////
                                ERRORS
    //////////////////////////////////////////////////////////////*/

    error NotDarwin();
    error PoolNotConfigured();
    error PoolAlreadyConfigured();
    error PoolAlreadyInitialized();
    error PoolNotInitialized();
    error NotDynamicFee();
    error WrongHook();
    error NativeCurrencyUnsupported();
    error InvalidConfig();
    error NotActive();
    error ZeroAmount();
    error InsufficientShares();
    error Slippage();
    error UnknownAction();

    /*//////////////////////////////////////////////////////////////
                                EVENTS
    //////////////////////////////////////////////////////////////*/

    event PoolConfigured(PoolId indexed poolId, PoolConfig cfg);
    event Deposit(
        PoolId indexed poolId,
        address indexed sender,
        address indexed to,
        uint256 amount0,
        uint256 amount1,
        uint256 shares
    );
    event Withdraw(
        PoolId indexed poolId,
        address indexed owner,
        address indexed to,
        uint256 shares,
        uint256 amount0,
        uint256 amount1
    );

    /*//////////////////////////////////////////////////////////////
                                STORAGE
    //////////////////////////////////////////////////////////////*/

    mapping(PoolId => PoolConfig) internal _config;
    mapping(PoolId => PoolState) internal _state;
    mapping(PoolId => PoolKey) internal _keys;
    mapping(PoolId => mapping(uint8 => Sleeve)) internal _sleeves;
    mapping(PoolId => Tape.State) internal _tape;
    mapping(PoolId => Tape.Sentinel) internal _sentinel;

    /// @dev Unlock router actions.
    uint8 internal constant ACTION_DEPOSIT = 1;
    uint8 internal constant ACTION_WITHDRAW = 2;
    uint8 internal constant ACTION_REBALANCE = 3;
    uint8 internal constant ACTION_SETTLE = 4;
    uint8 internal constant ACTION_REALLOCATE = 5;

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @notice ERC-6909 share id of a pool.
    function shareId(PoolId id) public pure returns (uint256) {
        return uint256(PoolId.unwrap(id));
    }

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

    /// @dev Solady defaults to transient storage only on mainnet; Unichain supports EIP-1153.
    function _useTransientReentrancyGuardOnlyOnMainnet() internal pure override returns (bool) {
        return false;
    }
}
