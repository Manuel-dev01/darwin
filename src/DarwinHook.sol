// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {VaultModule} from "./modules/VaultModule.sol";
import {SleeveModule} from "./modules/SleeveModule.sol";
import {EpochModule} from "./modules/EpochModule.sol";
import {PoolConfig, PoolState, Phase} from "./types/DarwinTypes.sol";
import {IDarwinTape} from "./interfaces/IDarwinTape.sol";
import {Tape} from "./libraries/Tape.sol";
import {TapeLogic} from "./libraries/TapeLogic.sol";

/// @title DarwinHook
/// @notice Curators compete on the same tape; the pool keeps score; capital follows proven skill.
/// @dev Hook flags 0x38C0: beforeInitialize, afterInitialize, beforeAddLiquidity, beforeSwap, afterSwap.
///      The pool is hook-exclusive: every external add reverts, and `noSelfCall` lets the hook's own adds through,
///      so the hook is the only liquidity owner and positions are attributed per sleeve by salt.
contract DarwinHook is VaultModule, SleeveModule, EpochModule, IUnlockCallback, IDarwinTape {
    using PoolIdLibrary for PoolKey;
    using LPFeeLibrary for uint24;
    using StateLibrary for IPoolManager;

    /// @notice While an epoch is overdue (or its reallocation unfinished), afterSwap re-nudges the keeper this often,
    ///         so one failed callback (stale oracle, TWAP gate) can't stall the engine.
    uint64 internal constant NUDGE_RETRY = 15 minutes;

    constructor(IPoolManager _poolManager, address _owner) BaseHook(_poolManager) {
        _initializeOwner(_owner);
    }

    /*//////////////////////////////////////////////////////////////
                              PERMISSIONS
    //////////////////////////////////////////////////////////////*/

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: true,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /*//////////////////////////////////////////////////////////////
                                ADMIN
    //////////////////////////////////////////////////////////////*/

    /// @notice Register a pool's configuration. Must happen before the pool is initialized.
    function configurePool(PoolKey calldata key, PoolConfig calldata cfg) external onlyOwner {
        if (address(key.hooks) != address(this)) revert WrongHook();
        if (key.fee != LPFeeLibrary.DYNAMIC_FEE_FLAG) revert NotDynamicFee();
        if (key.currency0.isAddressZero()) revert NativeCurrencyUnsupported();
        PoolId id = key.toId();
        PoolState storage ps = _state[id];
        if (ps.initialized) revert PoolAlreadyInitialized();
        if (
            address(cfg.oracle) == address(0) || cfg.epochLength == 0 || cfg.maxOracleDevBps == 0
                || cfg.maxOracleDevBps > 10_000 || cfg.floorBps > 10_000 || cfg.initialFee > LPFeeLibrary.MAX_LP_FEE
                || cfg.maxLive == 0 || cfg.maxLive > 8 || cfg.maxProbation > 4 || cfg.capacityMultiple == 0
                || cfg.minWidth < key.tickSpacing || cfg.maxWidth < cfg.minWidth || cfg.maxOffset <= 0
                || cfg.maxValueLossBps > 10_000
        ) revert InvalidConfig();
        _config[id] = cfg;
        _keys[id] = key;
        ps.configured = true;
        emit PoolConfigured(id, cfg);
    }

    /*//////////////////////////////////////////////////////////////
                             HOOK CALLBACKS
    //////////////////////////////////////////////////////////////*/

    function _beforeInitialize(address, PoolKey calldata key, uint160) internal view override returns (bytes4) {
        if (!key.fee.isDynamicFee()) revert NotDynamicFee();
        PoolState storage ps = _state[key.toId()];
        if (!ps.configured) revert PoolNotConfigured();
        if (ps.initialized) revert PoolAlreadyInitialized();
        return this.beforeInitialize.selector;
    }

    function _afterInitialize(address, PoolKey calldata key, uint160, int24 tick) internal override returns (bytes4) {
        PoolId id = key.toId();
        PoolState storage ps = _state[id];
        Tape.initialize(_tape[id], uint32(block.timestamp), tick);
        ps.initialized = true;
        ps.phase = Phase.Active;
        ps.endsAt = uint64(block.timestamp) + _config[id].epochLength;
        poolManager.updateDynamicLPFee(key, _config[id].initialFee);
        return this.afterInitialize.selector;
    }

    /// @dev Hook-exclusive pool. The hook's own adds skip this callback (`noSelfCall`).
    function _beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        internal
        pure
        override
        returns (bytes4)
    {
        revert NotDarwin();
    }

    /// @dev One tape observation per block: the pre-swap tick (a no-op SLOAD for later swaps in the same block).
    ///      No delta, no fee override.
    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        (, int24 tick,,) = poolManager.getSlot0(id);
        Tape.write(_tape[id], uint32(block.timestamp), tick);
        return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    /// @dev Two O(1) checks for the keeper. (1) Epoch overdue: emit `EpochDue` (Active) or re-emit the reallocation
    ///      cursor (Reallocating), at most once per `NUDGE_RETRY`. (2) Range sentinel: one slot read; only when the
    ///      tick has left the bracket of live boundaries does the cold path run (emit `SleeveOutOfRange`, recompute).
    function _afterSwap(address, PoolKey calldata key, SwapParams calldata, BalanceDelta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        PoolId id = key.toId();
        PoolState storage ps = _state[id];
        if (block.timestamp >= ps.endsAt && (ps.nudgedAt == 0 || block.timestamp >= ps.nudgedAt + NUDGE_RETRY)) {
            ps.nudgedAt = uint64(block.timestamp);
            if (ps.phase == Phase.Active) emit EpochDue(id, ps.epochIndex);
            else emit ReallocationStep(id, ps.epochIndex, ps.cursor, false);
        }
        (, int24 tick,,) = poolManager.getSlot0(id);
        if (Tape.crossed(_sentinel[id], tick)) _sentinelUpdate(id, true);
        return (this.afterSwap.selector, 0);
    }

    /*//////////////////////////////////////////////////////////////
                                 TAPE
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IDarwinTape
    /// @dev Deliberately not `nonReentrant`: strategies read it from inside the hook's guarded staticcall.
    function twapTick(PoolId poolId, uint32 window) external view returns (int24) {
        return int24(int256(TapeLogic.read(poolManager, poolId, _tape[poolId], window, false)));
    }

    /// @inheritdoc IDarwinTape
    /// @dev Deliberately not `nonReentrant` (see `twapTick`).
    function sigmaTicks(PoolId poolId, uint32 window) external view returns (uint256) {
        return TapeLogic.read(poolManager, poolId, _tape[poolId], window, true);
    }

    /*//////////////////////////////////////////////////////////////
                             UNLOCK ROUTER
    //////////////////////////////////////////////////////////////*/

    /// @notice Every PoolManager interaction runs here, inside one unlock per user action.
    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        (uint8 action, bytes memory payload) = abi.decode(data, (uint8, bytes));
        if (action == ACTION_DEPOSIT) {
            _unlockDeposit(payload);
            return "";
        }
        if (action == ACTION_WITHDRAW) return _unlockWithdraw(payload);
        if (action == ACTION_REBALANCE) {
            _unlockRebalance(payload);
            return "";
        }
        if (action == ACTION_REALLOCATE) {
            _unlockReallocate(payload);
            return "";
        }
        if (action == ACTION_SETTLE) {
            _unlockSettle(payload);
            return "";
        }
        revert UnknownAction();
    }
}
