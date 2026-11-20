// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {AbstractCallback} from "reactive-lib/abstract-base/AbstractCallback.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

import {IDarwinAutomation} from "../interfaces/IDarwinAutomation.sol";
import {IDarwinCallbackReceiver} from "./IDarwinCallbackReceiver.sol";
import {IDarwinKeeperTarget} from "./IDarwinKeeperTarget.sol";
import {IReactiveReserves} from "./IReactiveSystem.sol";

/// @title DarwinCallbackReceiver
/// @notice Destination of DarwinReactive's callbacks on Unichain Sepolia. Turns each callback into calls on the
///         hook's permissionless automation entrypoints for one pool.
/// @dev Access: a callback must come from the callback proxy (`authorizedSenderOnly`) and carry this receiver's RVM id
///      as its first argument (`rvmIdOnly`). On the current network that id is the **reactive contract's address**,
///      not the deployer, so it is set from the constructor (precomputed RSC address) or once via `setRvmId`. Until
///      it is set every callback reverts (reactive-lib alone would accept any id while `rvm_id == 0`).
///
///      Every hook call is wrapped in try/catch: the hook self-gates (time, phase, oracle, rate limits), so a race such
///      as "already settled" is an expected outcome, recorded in `Executed`, and never fails the callback.
///
///      Funding: deliveries are paid from this receiver's reserves at the proxy, credited only by
///      `proxy.depositTo{value: x}(receiver)` (see `topUpProxy`); value sent with the deployment does not count.
contract DarwinCallbackReceiver is AbstractCallback, IDarwinCallbackReceiver {
    /// @notice Reallocation steps per callback. A full epoch needs 2 x sleeveCount steps; one step costs about 150k
    ///         gas, so 4 steps fit the default 3,000,000 callback gas with room for proxy overhead (and, after
    ///         `onEpochDue`, a ~400k settle).
    uint8 public constant DEFAULT_REALLOC_BATCH = 4;
    /// @notice `SleeveStatus.Live` as returned by `hook.sleeveStatus`.
    uint8 public constant STATUS_LIVE = 2;

    /// @notice Reactive callback proxy on this chain (the only accepted `msg.sender` for callbacks).
    address public immutable callbackProxy;
    /// @notice DarwinHook.
    IDarwinKeeperTarget public immutable hook;
    /// @notice Id of the automated pool (`PoolId.unwrap(key.toId())`).
    bytes32 public immutable poolId;
    /// @notice Deployer; sets the RVM id once, tunes the batch size, manages funds.
    address public immutable owner;

    PoolKey internal _key;
    /// @notice `maxSteps` passed to `hook.reallocate` per callback.
    uint8 public reallocBatch;
    /// @notice True once the RVM id is set (constructor or `setRvmId`); it can never change afterwards.
    bool public rvmIdLocked;

    /// @notice Successful hook calls, for testnet evidence.
    uint256 public settles;
    uint256 public reallocs;
    uint256 public rebalances;
    /// @notice Hook calls that reverted and were caught.
    uint256 public failures;

    /// @notice One per hook call. `revertData` holds at most the 4-byte error selector.
    event Executed(bytes4 indexed action, bool ok, bytes revertData);
    event RvmIdSet(address rvmId);
    event ReallocBatchSet(uint8 batch);

    error NotOwner();
    error ZeroAddress();
    error KeyHookMismatch();
    error WrongPool();
    error RvmIdUnset();
    error RvmIdAlreadySet();
    error ZeroBatch();
    error TransferFailed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @dev Runs after `authorizedSenderOnly` and `rvmIdOnly`: closes the "any id while unset" gap and pins the pool.
    modifier checked(bytes32 pid) {
        if (rvm_id == address(0)) revert RvmIdUnset();
        if (pid != poolId) revert WrongPool();
        _;
    }

    /// @param callbackProxy_ Reactive callback proxy (Unichain Sepolia: 0x775c9B990ADe401060B78D0e98684eEf8d2466C1).
    /// @param hook_ DarwinHook; must equal `key_.hooks`.
    /// @param key_ The automated pool.
    /// @param rscId DarwinReactive's address on Lasna (precomputed), or address(0) to set later via `setRvmId`.
    constructor(address callbackProxy_, address hook_, PoolKey memory key_, address rscId)
        payable
        AbstractCallback(callbackProxy_)
    {
        if (callbackProxy_ == address(0) || hook_ == address(0)) revert ZeroAddress();
        if (address(key_.hooks) != hook_) revert KeyHookMismatch();
        callbackProxy = callbackProxy_;
        hook = IDarwinKeeperTarget(hook_);
        poolId = PoolId.unwrap(key_.toId());
        owner = msg.sender;
        _key = key_;
        reallocBatch = DEFAULT_REALLOC_BATCH;
        emit ReallocBatchSet(DEFAULT_REALLOC_BATCH);

        // AbstractCallback defaults rvm_id to the deployer, which the current network never sends.
        rvm_id = rscId;
        if (rscId != address(0)) {
            rvmIdLocked = true;
            emit RvmIdSet(rscId);
        }
    }

    /*//////////////////////////////////////////////////////////////
                               CALLBACKS
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IDarwinCallbackReceiver
    function onEpochDue(address rvm, bytes32 pid) external authorizedSenderOnly rvmIdOnly(rvm) checked(pid) {
        PoolKey memory key_ = _key;
        bool ok;
        try hook.settleEpoch(key_) {
            ok = true;
            ++settles;
            emit Executed(IDarwinAutomation.settleEpoch.selector, true, "");
        } catch (bytes memory reason) {
            _failed(IDarwinAutomation.settleEpoch.selector, reason);
        }
        if (ok) _reallocate(key_);
    }

    /// @inheritdoc IDarwinCallbackReceiver
    function onReallocate(address rvm, bytes32 pid) external authorizedSenderOnly rvmIdOnly(rvm) checked(pid) {
        _reallocate(_key);
    }

    /// @inheritdoc IDarwinCallbackReceiver
    function onOutOfRange(address rvm, bytes32 pid, uint8 sleeveId)
        external
        authorizedSenderOnly
        rvmIdOnly(rvm)
        checked(pid)
    {
        _rebalance(_key, sleeveId);
    }

    /// @inheritdoc IDarwinCallbackReceiver
    function onOracleMove(address rvm, bytes32 pid) external authorizedSenderOnly rvmIdOnly(rvm) checked(pid) {
        PoolKey memory key_ = _key;
        PoolId id = PoolId.wrap(pid);
        uint8 count;
        try hook.sleeveCount(id) returns (uint8 n) {
            count = n;
        } catch (bytes memory reason) {
            _failed(IDarwinKeeperTarget.sleeveCount.selector, reason);
            return;
        }
        for (uint8 i; i < count; ++i) {
            bool live;
            try hook.sleeveStatus(id, i) returns (uint8 status) {
                live = status == STATUS_LIVE;
            } catch {}
            if (live) _rebalance(key_, i);
        }
    }

    function _reallocate(PoolKey memory key_) internal {
        try hook.reallocate(key_, reallocBatch) returns (bool) {
            ++reallocs;
            emit Executed(IDarwinAutomation.reallocate.selector, true, "");
        } catch (bytes memory reason) {
            _failed(IDarwinAutomation.reallocate.selector, reason);
        }
    }

    function _rebalance(PoolKey memory key_, uint8 sleeveId) internal {
        try hook.rebalanceSleeve(key_, sleeveId) {
            ++rebalances;
            emit Executed(IDarwinAutomation.rebalanceSleeve.selector, true, "");
        } catch (bytes memory reason) {
            _failed(IDarwinAutomation.rebalanceSleeve.selector, reason);
        }
    }

    function _failed(bytes4 action, bytes memory reason) internal {
        if (reason.length > 4) {
            assembly ("memory-safe") {
                mstore(reason, 4)
            }
        }
        ++failures;
        emit Executed(action, false, reason);
    }

    /*//////////////////////////////////////////////////////////////
                                 OWNER
    //////////////////////////////////////////////////////////////*/

    /// @notice Set the RVM id (the DarwinReactive address) once, if the constructor got address(0).
    function setRvmId(address rscId) external onlyOwner {
        if (rvmIdLocked) revert RvmIdAlreadySet();
        if (rscId == address(0)) revert ZeroAddress();
        rvm_id = rscId;
        rvmIdLocked = true;
        emit RvmIdSet(rscId);
    }

    /// @notice Set the reallocation batch size (`maxSteps` per `reallocate` call).
    function setReallocBatch(uint8 batch) external onlyOwner {
        if (batch == 0) revert ZeroBatch();
        reallocBatch = batch;
        emit ReallocBatchSet(batch);
    }

    /// @notice Deposit this contract's whole native balance (including `msg.value`) into its proxy reserves.
    function topUpProxy() external payable onlyOwner {
        IReactiveReserves(callbackProxy).depositTo{value: address(this).balance}(address(this));
    }

    /// @notice Recover native funds held by this contract (not its reserves at the proxy).
    function withdraw(address payable to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    /*//////////////////////////////////////////////////////////////
                                 VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice The RVM id every callback must carry (the DarwinReactive address once set).
    function authorizedRvmId() external view returns (address) {
        return rvm_id;
    }

    /// @notice The automated pool's key.
    function poolKey() external view returns (PoolKey memory) {
        return _key;
    }

    /// @notice This receiver's prepaid reserves at the callback proxy.
    function proxyReserves() external view returns (uint256) {
        return IReactiveReserves(callbackProxy).reserves(address(this));
    }

    /// @notice This receiver's outstanding debt at the callback proxy.
    function proxyDebt() external view returns (uint256) {
        return IReactiveReserves(callbackProxy).debt(address(this));
    }
}
