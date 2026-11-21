// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

import {DarwinTestBase} from "../utils/DarwinTestBase.sol";
import {MockStrategy} from "../utils/mocks/MockStrategy.sol";
import {DarwinCallbackReceiver} from "../../src/reactive/DarwinCallbackReceiver.sol";

/// @notice The Reactive callback receiver against the real hook (the unit suite uses a mock): settle + reallocate on
///         EpochDue, and the oracle-move sweep, whose sleeve reads now run through the hook's extension forwarder.
contract ReceiverHookTest is DarwinTestBase {
    address internal constant PROXY = 0x775c9B990ADe401060B78D0e98684eEf8d2466C1;
    address internal rsc = makeAddr("rsc");
    DarwinCallbackReceiver internal recv;

    function setUp() public override {
        vm.warp(1_000_000);
        super.setUp();
        MockStrategy passive = new MockStrategy();
        passive.set(TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 0, 0);
        MockStrategy narrow = new MockStrategy();
        narrow.set(-600, 600, 0, 0);
        ext.registerGenesisSleeve(key, address(0xA), passive, 0, 0);
        ext.registerGenesisSleeve(key, address(0xB), narrow, 0, 0);
        _deposit(alice, 100e18, 100e18);
        recv = new DarwinCallbackReceiver(PROXY, address(hook), key, rsc);
    }

    function test_epochDueSettlesAndReallocates() public {
        vm.prank(PROXY);
        recv.onEpochDue(rsc, PoolId.unwrap(pid));
        assertEq(lens.poolState(pid).epochIndex, 1, "epoch not advanced");
        assertGt(lens.sleeve(pid, 1).pos[0].liquidity, 0, "sleeve not funded");
    }

    function test_oracleMoveRebalancesEveryLiveSleeve() public {
        vm.prank(PROXY);
        recv.onEpochDue(rsc, PoolId.unwrap(pid));
        vm.warp(block.timestamp + 10 minutes);
        vm.prank(PROXY);
        recv.onOracleMove(rsc, PoolId.unwrap(pid));
        assertEq(recv.rebalances(), 2, "sleeveCount/sleeveStatus through the forwarder");
        assertEq(lens.sleeve(pid, 0).lastRebalance, block.timestamp);
        assertEq(lens.sleeve(pid, 1).lastRebalance, block.timestamp);
    }
}
