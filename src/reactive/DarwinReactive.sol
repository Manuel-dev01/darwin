// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {AbstractReactive} from "reactive-lib/abstract-base/AbstractReactive.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IDarwinEvents} from "../interfaces/IDarwinEvents.sol";
import {IDarwinCallbackReceiver} from "./IDarwinCallbackReceiver.sol";
import {CallbackRequest, IReactiveSystem} from "./IReactiveSystem.sol";

/// @notice The Chainlink aggregator event the oracle-move trigger listens to (emitted by the aggregator, not the proxy).
interface IChainlinkAnswerUpdated {
    event AnswerUpdated(int256 indexed current, uint256 indexed roundId, uint256 updatedAt);
}

/// @title DarwinReactive
/// @notice Reactive smart contract (Lasna) that turns Darwin hook events on Unichain Sepolia and Chainlink ETH/USD
///         updates on Ethereum Sepolia into callbacks on the Darwin callback receiver (Unichain Sepolia).
/// @dev Written for the Reactive Network as it behaves today (verified on Lasna), not as reactive-lib v0.2.0 assumes:
///      - `react` is called on the deployed instance by the system contract `0x8888…8888`, where reactive-lib's `vm`
///        flag is false, so `vmOnly` would revert every reaction. `react` is gated on `msg.sender == SYSTEM` instead
///        and returns quietly on any log it does not handle.
///      - Callbacks are requested with `SYSTEM.requestCallbackV_1_0(...)`; `emit Callback(...)` is ignored.
///      - The first payload argument is an `address(0)` placeholder that the network replaces with this contract's
///        address, so the receiver must authorize this contract's address as its RVM id.
///      - Gas limits cover the whole delivery transaction (proxy overhead included); below 100,000 the network drops
///        the request.
///      - Reactions are paid from reserves at `SYSTEM`; fund with `SYSTEM.depositTo{value: x}(address(this))` (or
///        `fundReserves` from this contract's balance). An indebted contract is inactive.
///
///      Every callback only saves keepers the wait: the hook entrypoints are permissionless and self-gating, so a
///      spurious or duplicated callback can at worst fail inside the receiver's try/catch.
///
///      Throttling. The reactive contract has no trustworthy view of origin-chain time, so:
///      - out-of-range callbacks are throttled per sleeve in origin-chain blocks (`log.block_number`), and
///      - oracle-move callbacks use the aggregator's own `updatedAt` (Sepolia time) from the event data.
///      Both are cost controls only; the hook enforces its own `minRebalanceInterval` on every rebalance.
contract DarwinReactive is AbstractReactive {
    /// @notice Callback gas limits per callback kind (total delivery gas on Unichain Sepolia).
    struct GasLimits {
        uint64 settle;
        uint64 reallocate;
        uint64 rebalance;
        uint64 oracleMove;
    }

    /*//////////////////////////////////////////////////////////////
                               CONSTANTS
    //////////////////////////////////////////////////////////////*/

    /// @notice Reactive system contract: calls `react`, takes callback requests, holds reserves.
    address public constant SYSTEM = 0x8888888888888888888888888888888888888888;
    /// @notice Origin of the hook events and destination of every callback.
    uint256 public constant UNICHAIN_SEPOLIA = 1301;
    /// @notice Origin of the Chainlink `AnswerUpdated` events.
    uint256 public constant ETH_SEPOLIA = 11155111;

    /// @notice Subscription topic0 values, taken from the event selectors so hook and RSC cannot drift apart
    ///         (immutable because `Event.selector` is not a compile-time constant).
    uint256 public immutable EPOCH_DUE_TOPIC = uint256(IDarwinEvents.EpochDue.selector);
    uint256 public immutable REALLOCATION_STEP_TOPIC = uint256(IDarwinEvents.ReallocationStep.selector);
    uint256 public immutable SLEEVE_OUT_OF_RANGE_TOPIC = uint256(IDarwinEvents.SleeveOutOfRange.selector);
    uint256 public immutable ANSWER_UPDATED_TOPIC = uint256(IChainlinkAnswerUpdated.AnswerUpdated.selector);

    uint64 public constant DEFAULT_SETTLE_GAS = 3_000_000;
    uint64 public constant DEFAULT_REALLOCATE_GAS = 3_000_000;
    uint64 public constant DEFAULT_REBALANCE_GAS = 1_500_000;
    uint64 public constant DEFAULT_ORACLE_MOVE_GAS = 3_000_000;
    /// @notice The network drops callback requests below this gas limit.
    uint64 public constant MIN_CALLBACK_GAS = 100_000;
    uint256 public constant MAX_BPS = 10_000;

    /*//////////////////////////////////////////////////////////////
                                 CONFIG
    //////////////////////////////////////////////////////////////*/

    /// @notice DarwinHook on Unichain Sepolia.
    address public immutable hook;
    /// @notice The Darwin pool this contract automates (`PoolId.unwrap(key.toId())`).
    bytes32 public immutable poolId;
    /// @notice DarwinCallbackReceiver on Unichain Sepolia.
    address public immutable receiver;
    /// @notice Chainlink ETH/USD aggregator on Ethereum Sepolia.
    address public immutable clAggregator;
    /// @notice Deployer; may pause, retune and withdraw.
    address public immutable owner;

    bool public paused;
    GasLimits internal _gas;
    /// @notice Minimum relative move of the Chainlink answer from the anchor that triggers `onOracleMove`.
    uint256 public oracleMoveBps;
    /// @notice Minimum aggregator time (`updatedAt` delta, seconds) between two oracle-move callbacks.
    uint32 public minOracleInterval;
    /// @notice Minimum Unichain Sepolia blocks between two out-of-range callbacks for the same sleeve.
    uint64 public minRebalanceBlocks;

    /*//////////////////////////////////////////////////////////////
                                 STATE
    //////////////////////////////////////////////////////////////*/

    /// @notice Reference answer: the first answer seen, then the answer at the last oracle-move trigger. Moves are
    ///         measured from here, so a slow drift in small steps still triggers once it adds up.
    int256 public anchorAnswer;
    /// @notice Most recent answer seen.
    int256 public lastSeenAnswer;
    /// @notice Aggregator `updatedAt` of the last oracle-move trigger (0 = never).
    uint256 public lastOracleTriggerAt;
    /// @notice First Unichain Sepolia block at which another out-of-range callback for a sleeve may be requested.
    mapping(uint8 sleeveId => uint256) public nextRebalanceBlock;
    /// @notice Calls to `react` from the system contract (evidence counter).
    uint256 public reactions;
    /// @notice Callback requests sent (evidence counter).
    uint256 public callbacksRequested;

    /*//////////////////////////////////////////////////////////////
                             EVENTS / ERRORS
    //////////////////////////////////////////////////////////////*/

    event CallbackRequested(bytes4 indexed callback, uint64 gasLimit);
    event PausedSet(bool paused);
    event GasLimitsSet(uint64 settle, uint64 reallocate, uint64 rebalance, uint64 oracleMove);
    event ThrottlesSet(uint256 oracleMoveBps, uint32 minOracleInterval, uint64 minRebalanceBlocks);

    error NotSystem();
    error NotOwner();
    error ZeroAddress();
    error ZeroPoolId();
    error GasLimitTooLow();
    error InvalidBps();
    error TransferFailed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @param hook_ DarwinHook on Unichain Sepolia.
    /// @param poolId_ The automated pool's id; hook subscriptions filter `topic_1` on it.
    /// @param receiver_ DarwinCallbackReceiver on Unichain Sepolia.
    /// @param clAggregator_ Chainlink ETH/USD aggregator on Ethereum Sepolia.
    /// @param oracleMoveBps_ Oracle-move threshold, 1..10,000 bps.
    /// @param minOracleInterval_ Seconds of aggregator time between oracle-move callbacks.
    /// @param minRebalanceBlocks_ Unichain Sepolia blocks between out-of-range callbacks for one sleeve.
    /// @param gas_ Callback gas limits; a zero field takes its `DEFAULT_*` value.
    constructor(
        address hook_,
        bytes32 poolId_,
        address receiver_,
        address clAggregator_,
        uint256 oracleMoveBps_,
        uint32 minOracleInterval_,
        uint64 minRebalanceBlocks_,
        GasLimits memory gas_
    ) payable {
        if (hook_ == address(0) || receiver_ == address(0) || clAggregator_ == address(0)) {
            revert ZeroAddress();
        }
        if (poolId_ == bytes32(0)) revert ZeroPoolId();
        hook = hook_;
        poolId = poolId_;
        receiver = receiver_;
        clAggregator = clAggregator_;
        owner = msg.sender;
        // Lets the current system contract pull debt from this contract's balance through `pay`.
        addAuthorizedSender(SYSTEM);

        if (gas_.settle == 0) gas_.settle = DEFAULT_SETTLE_GAS;
        if (gas_.reallocate == 0) gas_.reallocate = DEFAULT_REALLOCATE_GAS;
        if (gas_.rebalance == 0) gas_.rebalance = DEFAULT_REBALANCE_GAS;
        if (gas_.oracleMove == 0) gas_.oracleMove = DEFAULT_ORACLE_MOVE_GAS;
        _setGasLimits(gas_);
        _setThrottles(oracleMoveBps_, minOracleInterval_, minRebalanceBlocks_);

        if (!vm) {
            uint256 pid = uint256(poolId_);
            service.subscribe(UNICHAIN_SEPOLIA, hook_, EPOCH_DUE_TOPIC, pid, REACTIVE_IGNORE, REACTIVE_IGNORE);
            service.subscribe(UNICHAIN_SEPOLIA, hook_, REALLOCATION_STEP_TOPIC, pid, REACTIVE_IGNORE, REACTIVE_IGNORE);
            service.subscribe(UNICHAIN_SEPOLIA, hook_, SLEEVE_OUT_OF_RANGE_TOPIC, pid, REACTIVE_IGNORE, REACTIVE_IGNORE);
            service.subscribe(
                ETH_SEPOLIA, clAggregator_, ANSWER_UPDATED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
            );
        }
    }

    /*//////////////////////////////////////////////////////////////
                                 REACT
    //////////////////////////////////////////////////////////////*/

    /// @notice Entry point for subscribed logs. Only the system contract may call it; unhandled logs are ignored.
    function react(LogRecord calldata log) external {
        if (msg.sender != SYSTEM) revert NotSystem();
        ++reactions;
        if (paused) return;

        if (log.chain_id == UNICHAIN_SEPOLIA && log._contract == hook) {
            if (log.topic_1 != uint256(poolId)) return;
            if (log.topic_0 == EPOCH_DUE_TOPIC) {
                _request(
                    IDarwinCallbackReceiver.onEpochDue.selector,
                    _gas.settle,
                    abi.encodeCall(IDarwinCallbackReceiver.onEpochDue, (address(0), poolId))
                );
            } else if (log.topic_0 == REALLOCATION_STEP_TOPIC) {
                _onReallocationStep(log.data);
            } else if (log.topic_0 == SLEEVE_OUT_OF_RANGE_TOPIC) {
                _onOutOfRange(log.topic_2, log.block_number);
            }
        } else if (log.chain_id == ETH_SEPOLIA && log._contract == clAggregator && log.topic_0 == ANSWER_UPDATED_TOPIC)
        {
            _onAnswerUpdated(log.topic_1, log.data);
        }
    }

    /// @dev Data is `abi.encode(uint8 cursor, bool done)`; only an unfinished reallocation asks for another batch.
    function _onReallocationStep(bytes calldata data) internal {
        if (data.length < 64) return;
        bool done = uint256(bytes32(data[32:64])) != 0;
        if (done) return;
        _request(
            IDarwinCallbackReceiver.onReallocate.selector,
            _gas.reallocate,
            abi.encodeCall(IDarwinCallbackReceiver.onReallocate, (address(0), poolId))
        );
    }

    /// @dev `topic2` is the indexed `uint8 sleeveId`. Throttled per sleeve in origin-chain blocks.
    function _onOutOfRange(uint256 topic2, uint256 blockNumber) internal {
        if (topic2 > type(uint8).max) return;
        uint8 sleeveId = uint8(topic2);
        if (blockNumber < nextRebalanceBlock[sleeveId]) return;
        nextRebalanceBlock[sleeveId] = blockNumber + minRebalanceBlocks;
        _request(
            IDarwinCallbackReceiver.onOutOfRange.selector,
            _gas.rebalance,
            abi.encodeCall(IDarwinCallbackReceiver.onOutOfRange, (address(0), poolId, sleeveId))
        );
    }

    /// @dev `topic1` is the indexed `int256 current`; data is `abi.encode(uint256 updatedAt)`. The first answer only
    ///      seeds the anchor. A trigger needs |current - anchor| >= anchor * oracleMoveBps / 10,000 and, after the first
    ///      trigger, `updatedAt >= lastOracleTriggerAt + minOracleInterval`; it then re-anchors at `current`.
    function _onAnswerUpdated(uint256 topic1, bytes calldata data) internal {
        if (data.length < 32) return;
        int256 current = int256(topic1);
        if (current <= 0) return;
        lastSeenAnswer = current;

        int256 anchor = anchorAnswer;
        if (anchor == 0) {
            anchorAnswer = current;
            return;
        }
        uint256 move = current > anchor ? uint256(current - anchor) : uint256(anchor - current);
        if (move < Math.mulDiv(uint256(anchor), oracleMoveBps, MAX_BPS, Math.Rounding.Ceil)) return;

        uint256 updatedAt = uint256(bytes32(data[0:32]));
        uint256 last = lastOracleTriggerAt;
        if (last != 0 && updatedAt < last + minOracleInterval) return;

        anchorAnswer = current;
        lastOracleTriggerAt = updatedAt;
        _request(
            IDarwinCallbackReceiver.onOracleMove.selector,
            _gas.oracleMove,
            abi.encodeCall(IDarwinCallbackReceiver.onOracleMove, (address(0), poolId))
        );
    }

    function _request(bytes4 callback, uint64 gasLimit, bytes memory payload) internal {
        IReactiveSystem(SYSTEM)
            .requestCallbackV_1_0(
                CallbackRequest({chainId: UNICHAIN_SEPOLIA, target: receiver, gasLimit: gasLimit, payload: payload})
            );
        ++callbacksRequested;
        emit CallbackRequested(callback, gasLimit);
    }

    /*//////////////////////////////////////////////////////////////
                                 OWNER
    //////////////////////////////////////////////////////////////*/

    /// @notice Stop requesting callbacks. Reactions still arrive (and are billed) but return immediately.
    function pause() external onlyOwner {
        paused = true;
        emit PausedSet(true);
    }

    function unpause() external onlyOwner {
        paused = false;
        emit PausedSet(false);
    }

    /// @notice Replace all four callback gas limits; each must be at least `MIN_CALLBACK_GAS`.
    function setGasLimits(GasLimits calldata gas_) external onlyOwner {
        _setGasLimits(gas_);
    }

    /// @notice Retune the oracle-move threshold and both throttles.
    function setThrottles(uint256 oracleMoveBps_, uint32 minOracleInterval_, uint64 minRebalanceBlocks_)
        external
        onlyOwner
    {
        _setThrottles(oracleMoveBps_, minOracleInterval_, minRebalanceBlocks_);
    }

    /// @notice Move `amount` of this contract's own balance into its reserves at the system contract.
    function fundReserves(uint256 amount) external onlyOwner {
        IReactiveSystem(SYSTEM).depositTo{value: amount}(address(this));
    }

    /// @notice Recover native funds held by this contract (not its reserves at the system contract).
    function withdraw(address payable to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    function _setGasLimits(GasLimits memory g) internal {
        if (
            g.settle < MIN_CALLBACK_GAS || g.reallocate < MIN_CALLBACK_GAS || g.rebalance < MIN_CALLBACK_GAS
                || g.oracleMove < MIN_CALLBACK_GAS
        ) revert GasLimitTooLow();
        _gas = g;
        emit GasLimitsSet(g.settle, g.reallocate, g.rebalance, g.oracleMove);
    }

    function _setThrottles(uint256 bps, uint32 interval, uint64 blocks_) internal {
        if (bps == 0 || bps > MAX_BPS) revert InvalidBps();
        oracleMoveBps = bps;
        minOracleInterval = interval;
        minRebalanceBlocks = blocks_;
        emit ThrottlesSet(bps, interval, blocks_);
    }

    /*//////////////////////////////////////////////////////////////
                                 VIEWS
    //////////////////////////////////////////////////////////////*/

    function gasLimits() external view returns (GasLimits memory) {
        return _gas;
    }

    /// @notice This contract's prepaid reserves at the system contract.
    function systemReserves() external view returns (uint256) {
        return IReactiveSystem(SYSTEM).reserves(address(this));
    }

    /// @notice This contract's outstanding debt at the system contract (must be 0 for it to stay active).
    function systemDebt() external view returns (uint256) {
        return IReactiveSystem(SYSTEM).debt(address(this));
    }
}
