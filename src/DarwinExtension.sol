// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";

import {DarwinState} from "./modules/DarwinState.sol";
import {PoolConfig, PoolState, Sleeve, SleeveStatus, Phase, ExitClaim} from "./types/DarwinTypes.sol";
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
    /// @notice Sleeve slots per pool (live, probation and retired-not-yet-reused). Reallocation walks 2 steps per sleeve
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
                || cfg.maxValueLossBps > 10_000 || cfg.probationEpochs == 0 || cfg.minFee > cfg.initialFee
                || cfg.maxFee < cfg.initialFee || cfg.maxFee > LPFeeLibrary.MAX_LP_FEE || cfg.minStakeBps == 0
                || cfg.minStakeBps > 10_000 || cfg.remainderWidth < 0 || cfg.remainderWidth % key.tickSpacing != 0
                || (cfg.remainderWidth != 0 && (cfg.remainderWidth < cfg.minWidth || cfg.remainderWidth > cfg.maxWidth))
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
        if (ps.phase != Phase.Active) revert NotActive();
        // id 0 must be a genesis sleeve: the lowest-id live sleeve is the passive expert (uncapped, never retired)
        if (ps.liveCount == 0) revert NoPassiveExpert();
        if (ps.probationCount >= _config[id].maxProbation) revert TooManySleeves();
        if (stakeShares == 0) revert ZeroStake();
        if (uint256(stakeShares) * 10_000 < ps.totalShares * _config[id].minStakeBps) revert StakeTooSmall();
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
        sleeveId = _slot(id, ps);
        Sleeve storage s = _sleeves[id][sleeveId];
        s.curator = curator;
        s.strategy = strategy;
        s.status = status;
        s.perfFeeBps = perfFeeBps;
        if (stakeShares > 0) {
            // lock the shares in the hook; they return to `curator` through the exit timelock
            uint256 sid = shareId(id);
            balanceOf[msg.sender][sid] -= stakeShares;
            balanceOf[address(this)][sid] += stakeShares;
            emit Transfer(msg.sender, msg.sender, address(this), sid, stakeShares);
            s.stakeShares = stakeShares;
        }
        emit SleeveRegistered(id, sleeveId, curator, strategy, status);
    }

    /// @dev A retired, fully drained sleeve's id if there is one (its stake and fees already moved to the curator's
    ///      exit claim), otherwise a new id. At most maxLive + maxProbation sleeves are in use, so registration can't
    ///      be exhausted.
    function _slot(PoolId id, PoolState storage ps) internal returns (uint8 sleeveId) {
        uint8 n = ps.sleeveCount;
        for (; sleeveId < n; ++sleeveId) {
            Sleeve storage s = _sleeves[id][sleeveId];
            if (s.status == SleeveStatus.Retired && s.nPos == 0 && (s.idle0 | s.idle1) == 0) {
                delete _sleeves[id][sleeveId];
                delete _probes[id][sleeveId];
                return sleeveId;
            }
        }
        if (n >= MAX_SLEEVES) revert TooManySleeves();
        ps.sleeveCount = n + 1;
    }

    /*//////////////////////////////////////////////////////////////
                                CURATORS
    //////////////////////////////////////////////////////////////*/

    /// @notice Vote for the pool's LP fee (pips). At settlement the fee moves to the weight-weighted median of the live
    ///         curators' votes; 0 withdraws the vote (counts as the current fee).
    function voteFee(PoolKey calldata key, uint8 sleeveId, uint24 fee) external {
        PoolId id = key.toId();
        Sleeve storage s = _curated(id, sleeveId);
        PoolConfig storage cfg = _config[id];
        if (fee != 0 && (fee < cfg.minFee || fee > cfg.maxFee)) revert FeeOutOfBounds();
        s.feeVote = fee;
        emit FeeVoted(id, sleeveId, fee);
    }

    /// @notice Ask to leave. At the next settlement the sleeve retires: its capital returns to the vault, unvested fees
    ///         are burned, and stake plus vested fees become claimable by the curator after the 7-day timelock.
    function requestCuratorExit(PoolKey calldata key, uint8 sleeveId) external {
        PoolId id = key.toId();
        Sleeve storage s = _curated(id, sleeveId);
        if (sleeveId == 0) revert PassiveExpert(); // id 0 is always the passive expert (see registerSleeve)
        s.exiting = true;
        emit CuratorExitRequested(id, sleeveId);
    }

    /// @notice Pay a sleeve's vested performance-fee shares to its curator.
    function claimCuratorFees(PoolKey calldata key, uint8 sleeveId) external nonReentrant returns (uint256 shares) {
        PoolId id = key.toId();
        Sleeve storage s = _curated(id, sleeveId);
        shares = s.escrowVested;
        s.escrowVested = 0;
        _payShares(id, shares);
    }

    /// @notice After the timelock: pay a departed curator's stake and vested fees.
    function claimExit(PoolKey calldata key) external nonReentrant returns (uint256 shares) {
        PoolId id = key.toId();
        ExitClaim storage c = _exits[id][msg.sender];
        if (block.timestamp < c.unlockAt) revert ExitLocked();
        shares = c.shares;
        c.shares = 0;
        _payShares(id, shares);
    }

    /// @dev The caller's own sleeve, live or on probation.
    function _curated(PoolId id, uint8 sleeveId) internal view returns (Sleeve storage s) {
        s = _sleeves[id][sleeveId];
        if (s.curator != msg.sender || (s.status != SleeveStatus.Live && s.status != SleeveStatus.Probation)) {
            revert NotCurator();
        }
    }

    /// @dev Move shares out of the hook's custody to the caller.
    function _payShares(PoolId id, uint256 shares) internal {
        if (shares == 0) revert NothingToClaim();
        uint256 sid = shareId(id);
        balanceOf[address(this)][sid] -= shares;
        balanceOf[msg.sender][sid] += shares;
        emit Transfer(msg.sender, address(this), msg.sender, sid, shares);
        emit CuratorClaimed(id, msg.sender, shares);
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

    /// @notice A departed curator's pending shares and when they unlock.
    function exitClaim(PoolId id, address curator) external view returns (uint128 shares, uint64 unlockAt) {
        ExitClaim storage c = _exits[id][curator];
        return (c.shares, c.unlockAt);
    }

    /// @notice Number of sleeve slots used in a pool (ids 0 .. n-1; retired slots are reused).
    function sleeveCount(PoolId id) external view returns (uint8) {
        return _state[id].sleeveCount;
    }

    /// @notice A sleeve's status as uint8 (0 None, 1 Probation, 2 Live, 3 Retired).
    function sleeveStatus(PoolId id, uint8 sleeveId) external view returns (uint8) {
        return uint8(_sleeves[id][sleeveId].status);
    }
}
