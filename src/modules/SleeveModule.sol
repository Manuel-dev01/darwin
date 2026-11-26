// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {DarwinStorage} from "./DarwinStorage.sol";
import {PoolConfig, PoolState, Sleeve, SleeveStatus, Phase, PositionRef} from "../types/DarwinTypes.sol";
import {IDarwinStrategy} from "../interfaces/IDarwinStrategy.sol";
import {Guardrails} from "../libraries/Guardrails.sol";
import {SleeveLogic} from "../libraries/SleeveLogic.sol";

/// @title SleeveModule
/// @notice Curator sleeves: registration, and guarded rebalancing of each sleeve's base + limit positions.
/// @dev Every sleeve's positions use `salt = bytes32(uint256(sleeveId))`, so the PoolManager attributes fees to each
///      curator exactly, even when two sleeves hold the same range. Rebalances are claims-only: all removes and adds
///      run in one unlock and net-settle with one ERC-6909 mint or burn per currency.
abstract contract SleeveModule is DarwinStorage {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    error NotLive();
    error RateLimited();
    error UnknownSleeve();

    event SleeveRebalanced(
        PoolId indexed poolId,
        uint8 indexed sleeveId,
        IDarwinStrategy.RangeProposal ranges,
        uint128 baseLiquidity,
        uint128 limitLiquidity
    );

    /*//////////////////////////////////////////////////////////////
                               REBALANCE
    //////////////////////////////////////////////////////////////*/

    /// @notice Re-place a live sleeve's liquidity at its strategy's proposed ranges.
    /// @dev Permissionless but rate-limited. Requires a fresh oracle and the pool price within the deviation band;
    ///      the strategy's output is checked against every guardrail and value must be conserved at the oracle price.
    function rebalanceSleeve(PoolKey calldata key, uint8 sleeveId) external nonReentrant {
        PoolId id = key.toId();
        PoolState storage ps = _state[id];
        if (ps.phase != Phase.Active) revert NotActive();
        if (sleeveId >= ps.sleeveCount) revert UnknownSleeve();
        Sleeve storage s = _sleeves[id][sleeveId];
        if (s.status != SleeveStatus.Live) revert NotLive();
        PoolConfig storage cfg = _config[id];
        if (s.lastRebalance != 0 && block.timestamp < uint256(s.lastRebalance) + cfg.minRebalanceInterval) {
            revert RateLimited();
        }

        (uint160 sqrtOracle, int24 poolTick) = _gate(id, false);
        int24 oracleTick = TickMath.getTickAtSqrtPrice(sqrtOracle);

        IDarwinStrategy.RangeProposal memory r = SleeveLogic.proposeChecked(
            s.strategy,
            PoolId.unwrap(id),
            oracleTick,
            poolTick,
            Guardrails.Params({
                tickSpacing: key.tickSpacing, minWidth: cfg.minWidth, maxWidth: cfg.maxWidth, maxOffset: cfg.maxOffset
            })
        );

        s.lastRebalance = uint64(block.timestamp);
        poolManager.unlock(abi.encode(ACTION_REBALANCE, abi.encode(key, sleeveId, r, sqrtOracle)));
        _sentinelUpdate(id, false);
        emit SleeveRebalanced(id, sleeveId, r, s.pos[0].liquidity, s.nPos > 1 ? s.pos[1].liquidity : 0);
    }

    /// @dev Inside unlock: the liquidity work runs in SleeveLogic (delegatecall), then one claims net-settle per currency.
    function _unlockRebalance(bytes memory payload) internal {
        (PoolKey memory key, uint8 sleeveId, IDarwinStrategy.RangeProposal memory r, uint160 sqrtOracle) =
            abi.decode(payload, (PoolKey, uint8, IDarwinStrategy.RangeProposal, uint160));
        PoolId id = key.toId();
        (uint160 sqrtPool,,,) = poolManager.getSlot0(id);
        SleeveLogic.rebalance(
            poolManager,
            key,
            _sleeves[id][sleeveId],
            bytes32(uint256(sleeveId)),
            r,
            sqrtPool,
            sqrtOracle,
            _config[id].maxValueLossBps,
            _config[id].remainderWidth
        );
        _settleNetWithClaims(key.currency0);
        _settleNetWithClaims(key.currency1);
    }
}
