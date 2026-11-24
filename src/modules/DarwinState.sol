// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC6909} from "@uniswap/v4-core/src/ERC6909.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Ownable} from "solady/auth/Ownable.sol";
import {ReentrancyGuardTransient} from "solady/utils/ReentrancyGuardTransient.sol";

import {PoolConfig, PoolState, Sleeve, SleeveStatus, Probe, ExitClaim} from "../types/DarwinTypes.sol";
import {IDarwinEvents} from "../interfaces/IDarwinEvents.sol";
import {IDarwinStrategy} from "../interfaces/IDarwinStrategy.sol";
import {Tape} from "../libraries/Tape.sol";

/// @title DarwinState
/// @notice Every storage variable, error and event in Darwin. Both `DarwinHook` and `DarwinExtension` inherit exactly
///         this storage and nothing else, so the extension can run inside the hook by delegatecall.
/// @dev Rule: no other contract in the hook's or the extension's inheritance tree may declare a storage variable.
///      CI compares the two storage layouts (`script/check-layout.sh`).
abstract contract DarwinState is ERC6909, Ownable, ReentrancyGuardTransient, IDarwinEvents {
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
    error TooManySleeves();
    error PerfFeeTooHigh();
    error NotGenesis();
    error ZeroStake();
    error StakeTooSmall();
    error NoPassiveExpert();
    error NotCurator();
    error FeeOutOfBounds();
    error PassiveExpert();
    error ExitLocked();
    error NothingToClaim();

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
    event SleeveRegistered(
        PoolId indexed poolId,
        uint8 indexed sleeveId,
        address indexed curator,
        IDarwinStrategy strategy,
        SleeveStatus status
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
    mapping(PoolId => mapping(uint8 => Probe)) internal _probes;
    mapping(PoolId => mapping(address => ExitClaim)) internal _exits;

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

    /// @dev Solady defaults to transient storage only on mainnet; Unichain supports EIP-1153.
    function _useTransientReentrancyGuardOnlyOnMainnet() internal pure override returns (bool) {
        return false;
    }
}
