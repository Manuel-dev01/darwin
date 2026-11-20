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
import {PriceMath} from "../libraries/PriceMath.sol";
import {SleeveLogic} from "../libraries/SleeveLogic.sol";

/// @title SleeveModule
/// @notice Curator sleeves: registration, and guarded rebalancing of each sleeve's base + limit positions.
/// @dev Every sleeve's positions use `salt = bytes32(uint256(sleeveId))`, so the PoolManager attributes fees to each
///      curator exactly, even when two sleeves hold the same range. Rebalances are claims-only: all removes and adds
///      run in one unlock and net-settle with one ERC-6909 mint or burn per currency.
abstract contract SleeveModule is DarwinStorage {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint16 internal constant MAX_PERF_FEE_BPS = 2000;

    error NotLive();
    error RateLimited();
    error TooManySleeves();
    error PerfFeeTooHigh();
    error NotGenesis();
    error UnknownSleeve();
    error ZeroStake();

    event SleeveRegistered(
        PoolId indexed poolId,
        uint8 indexed sleeveId,
        address indexed curator,
        IDarwinStrategy strategy,
        SleeveStatus status
    );
    event SleeveRebalanced(
        PoolId indexed poolId,
        uint8 indexed sleeveId,
        IDarwinStrategy.RangeProposal ranges,
        uint128 baseLiquidity,
        uint128 limitLiquidity
    );

    /*//////////////////////////////////////////////////////////////
                              REGISTRATION
    //////////////////////////////////////////////////////////////*/

    /// @notice Register a new curator sleeve. It enters Probation; it receives capital only once promoted.
    /// @param stakeShares vault shares the curator locks in the hook (capacity is capped at k x stake)
    function registerSleeve(PoolKey calldata key, IDarwinStrategy strategy, uint16 perfFeeBps, uint128 stakeShares)
        external
        nonReentrant
        returns (uint8 sleeveId)
    {
        PoolId id = key.toId();
        PoolState storage ps = _state[id];
        if (!ps.initialized) revert PoolNotInitialized();
        if (ps.probationCount >= _config[id].maxProbation) revert TooManySleeves();
        if (stakeShares == 0) revert ZeroStake();
        ps.probationCount++;
        sleeveId = _register(id, msg.sender, strategy, perfFeeBps, stakeShares, SleeveStatus.Probation);
    }

    /// @notice Genesis only (epoch 0): the owner seeds the initial live sleeves, such as the passive full-range expert.
    function registerGenesisSleeve(
        PoolKey calldata key,
        address curator,
        IDarwinStrategy strategy,
        uint16 perfFeeBps,
        uint128 stakeShares
    ) external onlyOwner nonReentrant returns (uint8 sleeveId) {
        PoolId id = key.toId();
        PoolState storage ps = _state[id];
        if (!ps.initialized) revert PoolNotInitialized();
        if (ps.epochIndex != 0) revert NotGenesis();
        if (ps.liveCount >= _config[id].maxLive) revert TooManySleeves();
        ps.liveCount++;
        sleeveId = _register(id, curator, strategy, perfFeeBps, stakeShares, SleeveStatus.Live);
    }

    function _register(
        PoolId id,
        address curator,
        IDarwinStrategy strategy,
        uint16 perfFeeBps,
        uint128 stakeShares,
        SleeveStatus status
    ) internal returns (uint8 sleeveId) {
        if (perfFeeBps > MAX_PERF_FEE_BPS) revert PerfFeeTooHigh();
        if (address(strategy).code.length == 0) revert SleeveLogic.StrategyFailed();
        PoolState storage ps = _state[id];
        sleeveId = ps.sleeveCount++;
        Sleeve storage s = _sleeves[id][sleeveId];
        s.curator = curator;
        s.strategy = strategy;
        s.status = status;
        s.perfFeeBps = perfFeeBps;
        if (stakeShares > 0) {
            // lock the curator's shares in the hook (exit timelock in the fee module)
            uint256 sid = shareId(id);
            balanceOf[msg.sender][sid] -= stakeShares;
            balanceOf[address(this)][sid] += stakeShares;
            emit Transfer(msg.sender, msg.sender, address(this), sid, stakeShares);
            s.stakeShares = stakeShares;
        }
        emit SleeveRegistered(id, sleeveId, curator, strategy, status);
    }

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

        uint160 sqrtOracle = cfg.oracle.sqrtPriceX96();
        (uint160 sqrtPool, int24 poolTick,,) = poolManager.getSlot0(id);
        PriceMath.checkDeviation(sqrtPool, sqrtOracle, cfg.maxOracleDevBps);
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
            _config[id].maxValueLossBps
        );
        _settleNetWithClaims(key.currency0);
        _settleNetWithClaims(key.currency1);
    }

    /*//////////////////////////////////////////////////////////////
                                 VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice A sleeve's strategy proposal at `sqrtOracle`, after every guardrail. Reverts if the strategy fails or
    ///         any guardrail is violated. Used by reallocation (with try/catch) and by front ends.
    function previewRanges(PoolId id, uint8 sleeveId, uint160 sqrtOracle)
        external
        view
        returns (IDarwinStrategy.RangeProposal memory)
    {
        PoolKey storage key = _keys[id];
        PoolConfig storage cfg = _config[id];
        (, int24 poolTick,,) = poolManager.getSlot0(id);
        return SleeveLogic.proposeChecked(
            _sleeves[id][sleeveId].strategy,
            PoolId.unwrap(id),
            TickMath.getTickAtSqrtPrice(sqrtOracle),
            poolTick,
            Guardrails.Params({
                tickSpacing: key.tickSpacing, minWidth: cfg.minWidth, maxWidth: cfg.maxWidth, maxOffset: cfg.maxOffset
            })
        );
    }

    function sleeve(PoolId id, uint8 sleeveId) external view returns (Sleeve memory) {
        return _sleeves[id][sleeveId];
    }
}
