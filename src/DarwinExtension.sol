// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";

import {DarwinState} from "./modules/DarwinState.sol";
import {PoolConfig, PoolState, Sleeve, SleeveStatus} from "./types/DarwinTypes.sol";
import {IDarwinStrategy} from "./interfaces/IDarwinStrategy.sol";
import {Guardrails} from "./libraries/Guardrails.sol";
import {SleeveLogic} from "./libraries/SleeveLogic.sol";
import {VaultLogic} from "./libraries/VaultLogic.sol";
import {LensLogic} from "./libraries/LensLogic.sol";
import {PriceMath} from "./libraries/PriceMath.sol";

/// @title DarwinExtension
/// @notice Darwin's cold path: pool configuration, sleeve registration and every read-only view.
/// @dev Runs only inside `DarwinHook`, which forwards any selector it doesn't implement here by DELEGATECALL. Storage,
///      owner, reentrancy lock and `address(this)` are therefore the hook's. Called directly, it only sees its own
///      empty storage, so nothing here can touch the hook's funds or state.
///      The hook keeps everything on the hot path (callbacks, deposit, withdraw, rebalance, settle, reallocate) and the
///      tape views that strategies read inside a gas-capped staticcall.
contract DarwinExtension is DarwinState {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint16 internal constant MAX_PERF_FEE_BPS = 2000;
    /// @notice Sleeves ever registered per pool (live, probation and retired). Reallocation walks 2 steps per sleeve
    ///         with a uint8 cursor, and every settlement scores each one.
    uint8 internal constant MAX_SLEEVES = 32;

    /// @notice Same PoolManager as the hook; immutables live in code, so delegatecall sees this value.
    IPoolManager public immutable poolManager;

    constructor(IPoolManager poolManager_) {
        poolManager = poolManager_;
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
                || cfg.maxValueLossBps > 10_000 || cfg.probationEpochs == 0
        ) revert InvalidConfig();
        _config[id] = cfg;
        _keys[id] = key;
        ps.configured = true;
        emit PoolConfigured(id, cfg);
    }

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
        if (ps.sleeveCount >= MAX_SLEEVES) revert TooManySleeves();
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
                                 VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice Vault NAV in token1 raw units at `sqrtPriceX96`: buffer + every sleeve's idle claims, position principal
    ///         (composition at `sqrtPriceX96`, not the pool price) and uncollected fees.
    function navAt(PoolId id, uint160 sqrtPriceX96) external view returns (uint256) {
        PoolState storage ps = _state[id];
        (uint256 s0, uint256 s1) = VaultLogic.sleevesAt(poolManager, id, _sleeves[id], ps.sleeveCount, sqrtPriceX96);
        return PriceMath.value(ps.buffer0 + s0, ps.buffer1 + s1, sqrtPriceX96);
    }

    /// @notice One sleeve's value at `sqrtPriceX96` (the score basis): idle + principal + uncollected fees.
    function sleeveValueAt(PoolId id, uint8 sleeveId, uint160 sqrtPriceX96)
        external
        view
        returns (uint256 value, uint256 amount0, uint256 amount1)
    {
        return VaultLogic.sleeveValueAt(poolManager, id, _sleeves[id], sleeveId, sqrtPriceX96);
    }

    /// @notice A sleeve's strategy proposal at `sqrtOracle`, after every guardrail. Reverts if the strategy fails or
    ///         any guardrail is violated. Used by reallocation (a try/catch self-call) and by front ends.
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

    /// @notice Raw struct reads for `DarwinLens` (0 = PoolState, 1 = PoolConfig, 2 = Sleeve, 3 = Probe), ABI-encoded.
    function lensData(PoolId id, uint8 what, uint8 sleeveId) external view returns (bytes memory) {
        if (what == LensLogic.POOL_STATE) return abi.encode(_state[id]);
        if (what == LensLogic.POOL_CONFIG) return abi.encode(_config[id]);
        if (what == LensLogic.PROBE) return abi.encode(_probes[id][sleeveId]);
        return abi.encode(_sleeves[id][sleeveId]);
    }

    /// @notice Number of sleeves ever registered in a pool (ids 0 .. n-1).
    function sleeveCount(PoolId id) external view returns (uint8) {
        return _state[id].sleeveCount;
    }

    /// @notice A sleeve's status as uint8 (0 None, 1 Probation, 2 Live, 3 Retired).
    function sleeveStatus(PoolId id, uint8 sleeveId) external view returns (uint8) {
        return uint8(_sleeves[id][sleeveId].status);
    }
}
