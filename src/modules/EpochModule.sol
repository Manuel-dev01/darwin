// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import {DarwinStorage} from "./DarwinStorage.sol";
import {PoolConfig, PoolState, Phase} from "../types/DarwinTypes.sol";
import {EpochLogic} from "../libraries/EpochLogic.sol";
import {FeeLogic} from "../libraries/FeeLogic.sol";

/// @title EpochModule
/// @notice The epoch engine. `settleEpoch` pokes every position, scores each sleeve mark-to-oracle against its own
///         epoch-start HODL basket and updates Hedge weights; `reallocate` then moves capital toward the new targets
///         in batches. Both are permissionless and self-gating, so any keeper (the Reactive callback receiver, a bot,
///         anyone) can drive them but none can force a premature or repeated action.
abstract contract EpochModule is DarwinStorage {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    error EpochNotOver();
    error NotReallocating();

    /// @notice The public track record: every live sleeve's new weight and this epoch's excess return.
    event EpochSettled(
        PoolId indexed poolId,
        uint32 indexed epochIndex,
        uint8[] sleeveIds,
        uint64[] weights,
        int256[] returnsWad,
        uint256 nav
    );

    /// @notice Settle the current epoch. The first settlement (epoch 0) may happen at any time: it ends genesis.
    function settleEpoch(PoolKey calldata key) external nonReentrant {
        PoolId id = key.toId();
        PoolState storage ps = _state[id];
        if (!ps.initialized) revert PoolNotInitialized();
        if (ps.phase != Phase.Active) revert NotActive();
        if (ps.epochIndex != 0 && block.timestamp < ps.endsAt) revert EpochNotOver();
        (uint160 sqrtOracle,) = _gate(id, true);

        poolManager.unlock(abi.encode(ACTION_SETTLE, abi.encode(key)));

        PoolConfig storage cfg = _config[id];
        EpochLogic.Settlement memory o =
            EpochLogic.scoreAndWeigh(poolManager, id, ps, cfg, _sleeves[id], _probes[id], _exits[id], sqrtOracle);
        // the hook holds every escrowed share; totalShares was already moved by the library
        if (o.minted != 0) _mint(address(this), shareId(id), o.minted);
        if (o.burned != 0) _burn(address(this), shareId(id), o.burned);

        (,,, uint24 current) = poolManager.getSlot0(id);
        uint24 fee = FeeLogic.medianFee(_sleeves[id], o.ids, o.weights, current, cfg.minFee, cfg.maxFee);
        if (fee != current) {
            poolManager.updateDynamicLPFee(key, fee);
            emit PoolFeeUpdated(id, ps.epochIndex, fee);
        }
        ps.settleSqrtPriceX96 = sqrtOracle;
        ps.phase = Phase.Reallocating;
        ps.cursor = 0;
        ps.nudgedAt = uint64(block.timestamp); // the receiver reallocates right away; nudge only if that stalls
        emit EpochSettled(id, ps.epochIndex, o.ids, o.weights, o.returnsWad, o.nav);
    }

    /// @notice Run up to `maxSteps` reallocation steps (2 per sleeve: release, then fund + re-place).
    /// @return done whether this call finished the epoch's reallocation (the next epoch then starts)
    function reallocate(PoolKey calldata key, uint8 maxSteps) external nonReentrant returns (bool done) {
        PoolId id = key.toId();
        PoolState storage ps = _state[id];
        if (ps.phase != Phase.Reallocating) revert NotReallocating();
        (uint160 sqrtOracle,) = _gate(id, false);

        uint256 total = uint256(ps.sleeveCount) * 2;
        uint256 from = ps.cursor;
        uint256 to = from + maxSteps;
        if (to > total) to = total;
        if (to > from) {
            poolManager.unlock(abi.encode(ACTION_REALLOCATE, abi.encode(key, from, to, sqrtOracle)));
            _sentinelUpdate(id, false);
        }
        ps.cursor = uint8(to);
        uint32 index = ps.epochIndex;
        if (to == total) {
            EpochLogic.snapshot(poolManager, id, ps, _sleeves[id], _probes[id], sqrtOracle);
            ps.epochIndex = index + 1;
            ps.endsAt = uint64(block.timestamp) + _config[id].epochLength;
            ps.phase = Phase.Active;
            ps.nudgedAt = 0;
            ps.cursor = 0;
            done = true;
        }
        emit ReallocationStep(id, index, uint8(to), done);
    }

    function _unlockSettle(bytes memory payload) internal {
        PoolKey memory key = abi.decode(payload, (PoolKey));
        PoolId id = key.toId();
        EpochLogic.pokeAll(poolManager, key, _sleeves[id], _state[id].sleeveCount);
        _settleNetWithClaims(key.currency0);
        _settleNetWithClaims(key.currency1);
    }

    function _unlockReallocate(bytes memory payload) internal {
        (PoolKey memory key, uint256 from, uint256 to, uint160 sqrtOracle) =
            abi.decode(payload, (PoolKey, uint256, uint256, uint160));
        PoolId id = key.toId();
        (uint160 sqrtPool,,,) = poolManager.getSlot0(id);
        EpochLogic.steps(poolManager, key, id, _state[id], _config[id], _sleeves[id], from, to, sqrtOracle, sqrtPool);
        _settleNetWithClaims(key.currency0);
        _settleNetWithClaims(key.currency1);
    }
}
