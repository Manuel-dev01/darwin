// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IReactive} from "reactive-lib/interfaces/IReactive.sol";

import {DarwinReactive, IChainlinkAnswerUpdated} from "../../../src/reactive/DarwinReactive.sol";
import {IDarwinEvents} from "../../../src/interfaces/IDarwinEvents.sol";
import {IReactiveSystem} from "../../../src/reactive/IReactiveSystem.sol";
import {MockReactiveSystem} from "../../utils/mocks/MockReactiveSystem.sol";
import {MockReactiveService} from "../../utils/mocks/MockReactiveService.sol";

contract DarwinReactiveTest is Test {
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;
    address constant SERVICE = 0x0000000000000000000000000000000000fffFfF;
    uint256 constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;
    address constant CL = 0x719E22E3D4b690E5d96cCb40619180B5427F14AE;

    address hook = makeAddr("hook");
    address receiver = makeAddr("receiver");
    bytes32 poolId = keccak256("darwin-pool");

    uint256 constant BPS = 50; // 0.5%
    uint32 constant INTERVAL = 600;
    uint64 constant REB_BLOCKS = 30;

    DarwinReactive rsc;
    MockReactiveSystem sys;

    function setUp() public {
        vm.etch(SYSTEM, type(MockReactiveSystem).runtimeCode);
        sys = MockReactiveSystem(payable(SYSTEM));
        rsc = _deploy(DarwinReactive.GasLimits(0, 0, 0, 0));
    }

    function _deploy(DarwinReactive.GasLimits memory g) internal returns (DarwinReactive) {
        return new DarwinReactive(hook, poolId, receiver, CL, BPS, INTERVAL, REB_BLOCKS, g);
    }

    function _log(uint256 chainId, address emitter, uint256 t0, uint256 t1, uint256 t2, bytes memory data, uint256 bn)
        internal
        pure
        returns (IReactive.LogRecord memory l)
    {
        l.chain_id = chainId;
        l._contract = emitter;
        l.topic_0 = t0;
        l.topic_1 = t1;
        l.topic_2 = t2;
        l.data = data;
        l.block_number = bn;
    }

    function _react(IReactive.LogRecord memory l) internal {
        vm.prank(SYSTEM);
        rsc.react(l);
    }

    function _epochDue() internal view returns (IReactive.LogRecord memory) {
        return _log(1301, hook, rsc.EPOCH_DUE_TOPIC(), uint256(poolId), 7, "", 100);
    }

    function _step(bool done) internal view returns (IReactive.LogRecord memory) {
        return _log(1301, hook, rsc.REALLOCATION_STEP_TOPIC(), uint256(poolId), 7, abi.encode(uint8(3), done), 100);
    }

    function _oor(uint8 sleeveId, uint256 bn) internal view returns (IReactive.LogRecord memory) {
        return _log(1301, hook, rsc.SLEEVE_OUT_OF_RANGE_TOPIC(), uint256(poolId), sleeveId, abi.encode(int24(-120)), bn);
    }

    function _answer(int256 current, uint256 updatedAt) internal view returns (IReactive.LogRecord memory) {
        return _log(11155111, CL, rsc.ANSWER_UPDATED_TOPIC(), uint256(current), 1, abi.encode(updatedAt), 0);
    }

    function _assertRequest(uint256 i, uint64 gasLimit, bytes memory payload) internal view {
        MockReactiveSystem.Recorded memory r = sys.request(i);
        assertEq(r.requester, address(rsc), "requester");
        assertEq(r.chainId, 1301, "chain");
        assertEq(r.target, receiver, "target");
        assertEq(r.gasLimit, gasLimit, "gas");
        assertEq(r.payload, payload, "payload");
    }

    /*//////////////////////////////////////////////////////////////
                             CONSTANTS / SETUP
    //////////////////////////////////////////////////////////////*/

    function test_topicsMatchEventSignatures() public view {
        assertEq(rsc.EPOCH_DUE_TOPIC(), uint256(keccak256("EpochDue(bytes32,uint32)")));
        assertEq(rsc.REALLOCATION_STEP_TOPIC(), uint256(keccak256("ReallocationStep(bytes32,uint32,uint8,bool)")));
        assertEq(rsc.SLEEVE_OUT_OF_RANGE_TOPIC(), uint256(keccak256("SleeveOutOfRange(bytes32,uint8,int24)")));
        assertEq(rsc.ANSWER_UPDATED_TOPIC(), 0x0559884fd3a460db3073b7fc896cc77986f16e378210ded43186175bf646fc5f);
        assertEq(IReactiveSystem.requestCallbackV_1_0.selector, bytes4(0x6407b0c1));
    }

    function test_defaultsAndConfig() public view {
        DarwinReactive.GasLimits memory g = rsc.gasLimits();
        assertEq(g.settle, 3_000_000);
        assertEq(g.reallocate, 3_000_000);
        assertEq(g.rebalance, 1_500_000);
        assertEq(g.oracleMove, 3_000_000);
        assertEq(rsc.owner(), address(this));
        assertEq(rsc.hook(), hook);
        assertEq(rsc.receiver(), receiver);
        assertEq(rsc.poolId(), poolId);
        assertEq(rsc.clAggregator(), CL);
    }

    function test_constructor_rejectsBadConfig() public {
        DarwinReactive.GasLimits memory g;
        vm.expectRevert(DarwinReactive.ZeroAddress.selector);
        new DarwinReactive(address(0), poolId, receiver, CL, BPS, INTERVAL, REB_BLOCKS, g);
        vm.expectRevert(DarwinReactive.ZeroPoolId.selector);
        new DarwinReactive(hook, bytes32(0), receiver, CL, BPS, INTERVAL, REB_BLOCKS, g);
        vm.expectRevert(DarwinReactive.InvalidBps.selector);
        new DarwinReactive(hook, poolId, receiver, CL, 0, INTERVAL, REB_BLOCKS, g);
        vm.expectRevert(DarwinReactive.GasLimitTooLow.selector);
        _deploy(DarwinReactive.GasLimits(99_999, 0, 0, 0));
    }

    function test_subscriptions_onReactiveNetwork() public {
        vm.etch(SERVICE, type(MockReactiveService).runtimeCode);
        DarwinReactive r = _deploy(DarwinReactive.GasLimits(0, 0, 0, 0));
        MockReactiveService svc = MockReactiveService(payable(SERVICE));
        assertEq(svc.subscriptionCount(), 4);

        uint256[4] memory chains = [uint256(1301), 1301, 1301, 11155111];
        address[4] memory targets = [hook, hook, hook, CL];
        uint256[4] memory t0 =
            [r.EPOCH_DUE_TOPIC(), r.REALLOCATION_STEP_TOPIC(), r.SLEEVE_OUT_OF_RANGE_TOPIC(), r.ANSWER_UPDATED_TOPIC()];
        uint256[4] memory t1 = [uint256(poolId), uint256(poolId), uint256(poolId), IGNORE];
        for (uint256 i; i < 4; ++i) {
            MockReactiveService.Subscription memory s = svc.subscription(i);
            assertEq(s.subscriber, address(r));
            assertEq(s.chainId, chains[i]);
            assertEq(s.target, targets[i]);
            assertEq(s.topic0, t0[i]);
            assertEq(s.topic1, t1[i]);
            assertEq(s.topic2, IGNORE);
            assertEq(s.topic3, IGNORE);
        }
    }

    /*//////////////////////////////////////////////////////////////
                                  REACT
    //////////////////////////////////////////////////////////////*/

    function test_react_revertsForNonSystem() public {
        IReactive.LogRecord memory l = _epochDue();
        vm.expectRevert(DarwinReactive.NotSystem.selector);
        rsc.react(l);
    }

    function test_epochDue_requestsSettleCallback() public {
        _react(_epochDue());
        assertEq(sys.requestCount(), 1);
        _assertRequest(0, 3_000_000, abi.encodeWithSignature("onEpochDue(address,bytes32)", address(0), poolId));
        assertEq(rsc.callbacksRequested(), 1);
        assertEq(rsc.reactions(), 1);
    }

    function test_reallocationStep_notDone_requestsReallocate() public {
        _react(_step(false));
        assertEq(sys.requestCount(), 1);
        _assertRequest(0, 3_000_000, abi.encodeWithSignature("onReallocate(address,bytes32)", address(0), poolId));
    }

    function test_reallocationStep_done_requestsNothing() public {
        _react(_step(true));
        assertEq(sys.requestCount(), 0);
    }

    function test_reallocationStep_malformedData_ignored() public {
        IReactive.LogRecord memory l = _step(false);
        l.data = abi.encode(uint8(1));
        _react(l);
        assertEq(sys.requestCount(), 0);
    }

    function test_outOfRange_requestsRebalance() public {
        _react(_oor(2, 100));
        assertEq(sys.requestCount(), 1);
        _assertRequest(
            0, 1_500_000, abi.encodeWithSignature("onOutOfRange(address,bytes32,uint8)", address(0), poolId, uint8(2))
        );
    }

    function test_outOfRange_throttledPerSleeve() public {
        _react(_oor(2, 100));
        _react(_oor(2, 100 + REB_BLOCKS - 1)); // throttled
        _react(_oor(3, 101)); // other sleeve is independent
        assertEq(sys.requestCount(), 2);
        _react(_oor(2, 100 + REB_BLOCKS)); // window elapsed
        assertEq(sys.requestCount(), 3);
        assertEq(rsc.nextRebalanceBlock(2), 100 + 2 * uint256(REB_BLOCKS));
    }

    function test_outOfRange_sleeveIdOverflowIgnored() public {
        IReactive.LogRecord memory l = _oor(0, 100);
        l.topic_2 = 256;
        _react(l);
        assertEq(sys.requestCount(), 0);
    }

    function test_unknownLogs_ignoredWithoutRevert() public {
        // unknown topic on the hook
        _react(_log(1301, hook, uint256(keccak256("Other()")), uint256(poolId), 0, "", 1));
        // right topic, wrong emitter
        _react(_log(1301, makeAddr("other"), rsc.EPOCH_DUE_TOPIC(), uint256(poolId), 0, "", 1));
        // right emitter and topic, wrong chain
        _react(_log(11155111, hook, rsc.EPOCH_DUE_TOPIC(), uint256(poolId), 0, "", 1));
        // aggregator topic from the wrong chain
        _react(_log(1301, CL, rsc.ANSWER_UPDATED_TOPIC(), 3000e8, 1, abi.encode(uint256(1)), 0));
        assertEq(sys.requestCount(), 0);
        assertEq(rsc.reactions(), 4);
    }

    function test_wrongPoolId_ignored() public {
        IReactive.LogRecord memory l = _epochDue();
        l.topic_1 = uint256(keccak256("other-pool"));
        _react(l);
        l = _step(false);
        l.topic_1 = 1;
        _react(l);
        assertEq(sys.requestCount(), 0);
    }

    function test_paused_requestsNothing() public {
        rsc.pause();
        _react(_epochDue());
        _react(_step(false));
        _react(_oor(1, 100));
        assertEq(sys.requestCount(), 0);
        rsc.unpause();
        _react(_epochDue());
        assertEq(sys.requestCount(), 1);
    }

    /*//////////////////////////////////////////////////////////////
                                  ORACLE
    //////////////////////////////////////////////////////////////*/

    function test_oracle_firstAnswerSeedsAnchor() public {
        _react(_answer(3000e8, 1000));
        assertEq(sys.requestCount(), 0);
        assertEq(rsc.anchorAnswer(), 3000e8);
        assertEq(rsc.lastSeenAnswer(), 3000e8);
    }

    function test_oracle_belowThreshold_noCallback() public {
        _react(_answer(3000e8, 1000));
        _react(_answer(3000e8 + 14.99e8, 2000)); // 0.4997% < 0.5%
        assertEq(sys.requestCount(), 0);
        assertEq(rsc.anchorAnswer(), 3000e8, "anchor kept");
    }

    function test_oracle_atThreshold_triggers() public {
        _react(_answer(3000e8, 1000));
        _react(_answer(3000e8 - 15e8, 2000)); // exactly -0.5%
        assertEq(sys.requestCount(), 1);
        _assertRequest(0, 3_000_000, abi.encodeWithSignature("onOracleMove(address,bytes32)", address(0), poolId));
        assertEq(rsc.anchorAnswer(), 2985e8);
        assertEq(rsc.lastOracleTriggerAt(), 2000);
    }

    function test_oracle_driftAccumulatesFromAnchor() public {
        _react(_answer(3000e8, 1000));
        _react(_answer(3009e8, 2000)); // +0.3%
        _react(_answer(3018e8, 3000)); // +0.6% from the anchor
        assertEq(sys.requestCount(), 1);
    }

    function test_oracle_secondMoveWithinInterval_none() public {
        _react(_answer(3000e8, 1000));
        _react(_answer(3100e8, 2000)); // trigger
        _react(_answer(3000e8, 2000 + INTERVAL - 1)); // big move, too soon
        assertEq(sys.requestCount(), 1);
        assertEq(rsc.anchorAnswer(), 3100e8, "anchor unchanged while throttled");
        _react(_answer(3000e8, 2000 + INTERVAL)); // interval elapsed
        assertEq(sys.requestCount(), 2);
    }

    function test_oracle_nonPositiveAnswerIgnored() public {
        _react(_answer(3000e8, 1000));
        _react(_answer(-1, 2000));
        _react(_answer(0, 3000));
        assertEq(sys.requestCount(), 0);
        assertEq(rsc.anchorAnswer(), 3000e8);
    }

    /*//////////////////////////////////////////////////////////////
                                  OWNER
    //////////////////////////////////////////////////////////////*/

    function test_owner_setGasLimits_appliesToRequests() public {
        rsc.setGasLimits(DarwinReactive.GasLimits(2_000_000, 1_000_000, 900_000, 800_000));
        _react(_epochDue());
        _react(_step(false));
        _react(_oor(0, 1));
        assertEq(sys.request(0).gasLimit, 2_000_000);
        assertEq(sys.request(1).gasLimit, 1_000_000);
        assertEq(sys.request(2).gasLimit, 900_000);

        vm.expectRevert(DarwinReactive.GasLimitTooLow.selector);
        rsc.setGasLimits(DarwinReactive.GasLimits(2_000_000, 1_000_000, 900_000, 1));
    }

    function test_owner_onlyOwner() public {
        address eve = makeAddr("eve");
        vm.startPrank(eve);
        vm.expectRevert(DarwinReactive.NotOwner.selector);
        rsc.pause();
        vm.expectRevert(DarwinReactive.NotOwner.selector);
        rsc.unpause();
        vm.expectRevert(DarwinReactive.NotOwner.selector);
        rsc.setGasLimits(DarwinReactive.GasLimits(1e6, 1e6, 1e6, 1e6));
        vm.expectRevert(DarwinReactive.NotOwner.selector);
        rsc.setThrottles(10, 1, 1);
        vm.expectRevert(DarwinReactive.NotOwner.selector);
        rsc.fundReserves(0);
        vm.expectRevert(DarwinReactive.NotOwner.selector);
        rsc.withdraw(payable(eve), 0);
        vm.stopPrank();
    }

    function test_owner_fundReservesAndWithdraw() public {
        vm.deal(address(rsc), 2 ether);
        rsc.fundReserves(1.5 ether);
        assertEq(sys.reserves(address(rsc)), 1.5 ether);
        assertEq(rsc.systemReserves(), 1.5 ether);
        assertEq(rsc.systemDebt(), 0);

        address payable to = payable(makeAddr("to"));
        rsc.withdraw(to, 0.5 ether);
        assertEq(to.balance, 0.5 ether);
        assertEq(address(rsc).balance, 0);
    }

    function test_owner_setThrottles() public {
        rsc.setThrottles(100, 60, 5);
        assertEq(rsc.oracleMoveBps(), 100);
        assertEq(rsc.minOracleInterval(), 60);
        assertEq(rsc.minRebalanceBlocks(), 5);
        vm.expectRevert(DarwinReactive.InvalidBps.selector);
        rsc.setThrottles(10_001, 60, 5);
    }

    /// @dev The event selectors exist on the interfaces the hook and the aggregator emit from.
    function test_selectorsSourcedFromInterfaces() public view {
        assertEq(rsc.EPOCH_DUE_TOPIC(), uint256(IDarwinEvents.EpochDue.selector));
        assertEq(rsc.REALLOCATION_STEP_TOPIC(), uint256(IDarwinEvents.ReallocationStep.selector));
        assertEq(rsc.SLEEVE_OUT_OF_RANGE_TOPIC(), uint256(IDarwinEvents.SleeveOutOfRange.selector));
        assertEq(rsc.ANSWER_UPDATED_TOPIC(), uint256(IChainlinkAnswerUpdated.AnswerUpdated.selector));
    }
}
