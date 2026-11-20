// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

import {DarwinCallbackReceiver} from "../../../src/reactive/DarwinCallbackReceiver.sol";
import {IDarwinAutomation} from "../../../src/interfaces/IDarwinAutomation.sol";
import {IDarwinKeeperTarget} from "../../../src/reactive/IDarwinKeeperTarget.sol";
import {SleeveStatus} from "../../../src/types/DarwinTypes.sol";
import {MockReactiveHook} from "../../utils/mocks/MockReactiveHook.sol";
import {MockReactiveSystem} from "../../utils/mocks/MockReactiveSystem.sol";

contract DarwinCallbackReceiverTest is Test {
    address constant PROXY = 0x775c9B990ADe401060B78D0e98684eEf8d2466C1;

    MockReactiveHook hook;
    DarwinCallbackReceiver recv;
    PoolKey key;
    bytes32 pid;
    address rsc = makeAddr("rsc");

    event Executed(bytes4 indexed action, bool ok, bytes revertData);

    function setUp() public {
        hook = new MockReactiveHook();
        key = PoolKey({
            currency0: Currency.wrap(address(0x1000)),
            currency1: Currency.wrap(address(0x2000)),
            fee: 0x800000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        pid = PoolId.unwrap(key.toId());
        recv = new DarwinCallbackReceiver(PROXY, address(hook), key, rsc);
    }

    function _statuses(uint8[4] memory s) internal pure returns (uint8[] memory out) {
        out = new uint8[](4);
        for (uint256 i; i < 4; ++i) {
            out[i] = s[i];
        }
    }

    /*//////////////////////////////////////////////////////////////
                                  ACCESS
    //////////////////////////////////////////////////////////////*/

    function test_constructor_state() public view {
        assertEq(recv.authorizedRvmId(), rsc);
        assertTrue(recv.rvmIdLocked());
        assertEq(recv.poolId(), pid);
        assertEq(address(recv.hook()), address(hook));
        assertEq(recv.callbackProxy(), PROXY);
        assertEq(recv.owner(), address(this));
        assertEq(recv.reallocBatch(), 4);
        assertEq(PoolId.unwrap(recv.poolKey().toId()), pid);
    }

    function test_constructor_rejectsKeyForOtherHook() public {
        vm.expectRevert(DarwinCallbackReceiver.KeyHookMismatch.selector);
        new DarwinCallbackReceiver(PROXY, makeAddr("otherHook"), key, rsc);
    }

    function test_wrongSender_reverts() public {
        vm.prank(rsc);
        vm.expectRevert(bytes("Authorized sender only"));
        recv.onEpochDue(rsc, pid);
    }

    function test_wrongRvmId_reverts() public {
        vm.startPrank(PROXY);
        vm.expectRevert(bytes("Authorized RVM ID only"));
        recv.onEpochDue(address(this), pid);
        vm.expectRevert(bytes("Authorized RVM ID only"));
        recv.onReallocate(address(0), pid);
        vm.stopPrank();
    }

    function test_poolIdMismatch_reverts() public {
        vm.startPrank(PROXY);
        vm.expectRevert(DarwinCallbackReceiver.WrongPool.selector);
        recv.onEpochDue(rsc, keccak256("other"));
        vm.expectRevert(DarwinCallbackReceiver.WrongPool.selector);
        recv.onOutOfRange(rsc, keccak256("other"), 0);
        vm.stopPrank();
    }

    function test_unsetRvmId_rejectsEverything_thenSetOnce() public {
        DarwinCallbackReceiver r = new DarwinCallbackReceiver(PROXY, address(hook), key, address(0));
        assertFalse(r.rvmIdLocked());
        vm.prank(PROXY);
        vm.expectRevert(DarwinCallbackReceiver.RvmIdUnset.selector);
        r.onEpochDue(rsc, pid);

        vm.prank(makeAddr("eve"));
        vm.expectRevert(DarwinCallbackReceiver.NotOwner.selector);
        r.setRvmId(rsc);

        vm.expectRevert(DarwinCallbackReceiver.ZeroAddress.selector);
        r.setRvmId(address(0));

        r.setRvmId(rsc);
        assertEq(r.authorizedRvmId(), rsc);
        vm.expectRevert(DarwinCallbackReceiver.RvmIdAlreadySet.selector);
        r.setRvmId(makeAddr("other"));

        vm.prank(PROXY);
        r.onEpochDue(rsc, pid);
        assertEq(hook.settleCalls(), 1);
    }

    function test_setRvmId_lockedWhenConstructedWithId() public {
        vm.expectRevert(DarwinCallbackReceiver.RvmIdAlreadySet.selector);
        recv.setRvmId(makeAddr("other"));
    }

    /*//////////////////////////////////////////////////////////////
                                CALLBACKS
    //////////////////////////////////////////////////////////////*/

    function test_onEpochDue_settlesThenReallocatesOnce() public {
        vm.expectEmit(true, false, false, true, address(recv));
        emit Executed(IDarwinAutomation.settleEpoch.selector, true, "");
        vm.expectEmit(true, false, false, true, address(recv));
        emit Executed(IDarwinAutomation.reallocate.selector, true, "");
        vm.prank(PROXY);
        recv.onEpochDue(rsc, pid);
        assertEq(hook.settleCalls(), 1);
        assertEq(hook.reallocateCalls(), 1);
        assertEq(hook.lastMaxSteps(), 4);
        assertEq(hook.lastKeyId(), pid);
        assertEq(recv.settles(), 1);
        assertEq(recv.reallocs(), 1);
    }

    function test_onEpochDue_settleRevertCaught_noReallocate() public {
        hook.setRevertSettle(true);
        vm.expectEmit(true, false, false, true, address(recv));
        emit Executed(
            IDarwinAutomation.settleEpoch.selector, false, abi.encodeWithSelector(MockReactiveHook.MockRevert.selector)
        );
        vm.prank(PROXY);
        recv.onEpochDue(rsc, pid);
        assertEq(hook.settleCalls(), 0);
        assertEq(hook.reallocateCalls(), 0);
        assertEq(recv.failures(), 1);
        assertEq(recv.settles(), 0);
    }

    function test_onReallocate_usesBatch() public {
        recv.setReallocBatch(3);
        vm.prank(PROXY);
        recv.onReallocate(rsc, pid);
        assertEq(hook.reallocateCalls(), 1);
        assertEq(hook.lastMaxSteps(), 3);
        assertEq(hook.settleCalls(), 0);
    }

    function test_onReallocate_revertCaught() public {
        hook.setRevertReallocate(true);
        vm.prank(PROXY);
        recv.onReallocate(rsc, pid);
        assertEq(recv.failures(), 1);
        assertEq(recv.reallocs(), 0);
    }

    function test_onOutOfRange_rebalancesThatSleeve() public {
        vm.prank(PROXY);
        recv.onOutOfRange(rsc, pid, 5);
        uint8[] memory r = hook.rebalanced();
        assertEq(r.length, 1);
        assertEq(r[0], 5);
        assertEq(recv.rebalances(), 1);
    }

    function test_onOutOfRange_revertCaught() public {
        hook.setRevertRebalance(5, true);
        vm.recordLogs();
        vm.prank(PROXY);
        recv.onOutOfRange(rsc, pid, 5);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[1], bytes32(IDarwinAutomation.rebalanceSleeve.selector));
        (bool ok, bytes memory data) = abi.decode(logs[0].data, (bool, bytes));
        assertFalse(ok);
        assertEq(data, abi.encodeWithSelector(MockReactiveHook.MockRevert.selector));
    }

    function test_onOracleMove_rebalancesOnlyLiveSleeves() public {
        // None, Live, Probation, Live: only sleeves 1 and 3 are Live
        hook.setSleeves(_statuses([uint8(0), 2, 1, 2]));
        vm.prank(PROXY);
        recv.onOracleMove(rsc, pid);
        uint8[] memory r = hook.rebalanced();
        assertEq(r.length, 2);
        assertEq(r[0], 1);
        assertEq(r[1], 3);
        assertEq(recv.rebalances(), 2);
    }

    function test_statusLiveMatchesEnum() public view {
        assertEq(recv.STATUS_LIVE(), uint8(SleeveStatus.Live));
    }

    function test_onOracleMove_oneFailureDoesNotStopOthers() public {
        hook.setSleeves(_statuses([uint8(2), 2, 3, 2]));
        hook.setRevertRebalance(1, true);
        vm.prank(PROXY);
        recv.onOracleMove(rsc, pid);
        uint8[] memory r = hook.rebalanced();
        assertEq(r.length, 2);
        assertEq(r[0], 0);
        assertEq(r[1], 3);
        assertEq(recv.failures(), 1);
    }

    function test_onOracleMove_viewRevertCaught() public {
        hook.setSleeves(_statuses([uint8(2), 2, 2, 2]));
        hook.setRevertViews(true);
        vm.expectEmit(true, false, false, true, address(recv));
        emit Executed(
            IDarwinKeeperTarget.sleeveCount.selector,
            false,
            abi.encodeWithSelector(MockReactiveHook.MockRevert.selector)
        );
        vm.prank(PROXY);
        recv.onOracleMove(rsc, pid);
        assertEq(hook.rebalanced().length, 0);
    }

    function test_longRevertDataTruncatedToSelector() public {
        // Error(string) revert from a hook that reverts with a reason.
        RevertingHook rh = new RevertingHook();
        PoolKey memory k = key;
        k.hooks = IHooks(address(rh));
        DarwinCallbackReceiver r = new DarwinCallbackReceiver(PROXY, address(rh), k, rsc);
        vm.expectEmit(true, false, false, true, address(r));
        emit Executed(IDarwinAutomation.rebalanceSleeve.selector, false, abi.encodePacked(bytes4(0x08c379a0)));
        vm.prank(PROXY);
        r.onOutOfRange(rsc, PoolId.unwrap(k.toId()), 0);
    }

    /*//////////////////////////////////////////////////////////////
                                  OWNER
    //////////////////////////////////////////////////////////////*/

    function test_owner_batchAndFunds() public {
        vm.expectRevert(DarwinCallbackReceiver.ZeroBatch.selector);
        recv.setReallocBatch(0);

        vm.etch(PROXY, type(MockReactiveSystem).runtimeCode);
        vm.deal(address(recv), 1 ether);
        recv.topUpProxy{value: 0.5 ether}();
        assertEq(recv.proxyReserves(), 1.5 ether);
        assertEq(recv.proxyDebt(), 0);
        assertEq(address(recv).balance, 0);

        vm.deal(address(recv), 1 ether);
        address payable to = payable(makeAddr("to"));
        recv.withdraw(to, 0.25 ether);
        assertEq(to.balance, 0.25 ether);

        vm.startPrank(makeAddr("eve"));
        vm.expectRevert(DarwinCallbackReceiver.NotOwner.selector);
        recv.withdraw(to, 1);
        vm.expectRevert(DarwinCallbackReceiver.NotOwner.selector);
        recv.setReallocBatch(2);
        vm.expectRevert(DarwinCallbackReceiver.NotOwner.selector);
        recv.topUpProxy();
        vm.stopPrank();
    }
}

/// @dev Reverts every automation call with a long `Error(string)` reason.
contract RevertingHook {
    function rebalanceSleeve(PoolKey calldata, uint8) external pure {
        revert("a long revert reason that is well over four bytes");
    }
}
