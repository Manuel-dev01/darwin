// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Ownable} from "solady/auth/Ownable.sol";

import {DarwinTestBase} from "../utils/DarwinTestBase.sol";
import {MockStrategy} from "../utils/mocks/MockStrategy.sol";
import {DarwinExtension} from "../../src/DarwinExtension.sol";
import {DarwinState} from "../../src/modules/DarwinState.sol";
import {PoolState} from "../../src/types/DarwinTypes.sol";

/// @notice The hook forwards unknown selectors to DarwinExtension by DELEGATECALL: the extension runs against the
///         hook's storage, owner and lock, and the implementation itself holds nothing that matters.
contract ExtensionTest is DarwinTestBase {
    DarwinExtension internal impl;
    MockStrategy internal strat;

    function setUp() public override {
        super.setUp();
        impl = DarwinExtension(hook.extension());
        strat = new MockStrategy();
        strat.set(TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 0, 0);
    }

    /// Extension functions called on the hook write the hook's storage (not the implementation's).
    function test_forwardedCallsWriteHookStorage() public {
        uint8 id = ext.registerGenesisSleeve(key, address(0xA), strat, 0, 0);
        assertEq(id, 0);
        assertEq(ext.sleeveCount(pid), 1);
        assertEq(lens.poolState(pid).liveCount, 1);
        assertEq(impl.sleeveCount(pid), 0, "implementation storage touched");
    }

    /// The hook's owner governs forwarded owner-only calls; nobody else passes.
    function test_forwardedCallsUseHookOwner() public {
        vm.prank(alice);
        vm.expectRevert(Ownable.Unauthorized.selector);
        ext.registerGenesisSleeve(key, alice, strat, 0, 0);
    }

    /// Calling the implementation directly reaches only its own empty storage: no owner, no pools.
    function test_directCallsToImplementationAreInert() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        impl.configurePool(key, defaultConfig(oracle));
        vm.expectRevert(DarwinState.PoolNotInitialized.selector);
        impl.registerSleeve(key, strat, 0, 1);
        PoolState memory ps = abi.decode(impl.lensData(pid, 0, 0), (PoolState));
        assertFalse(ps.initialized);
    }

    /// Unknown selectors still revert (the extension has no fallback of its own).
    function test_unknownSelectorReverts() public {
        (bool ok,) = address(hook).call(abi.encodeWithSignature("doesNotExist(uint256)", 1));
        assertFalse(ok);
    }

    /// The hook accepts no ETH through the forwarder.
    function test_forwarderIsNotPayable() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(hook).call{value: 1}(abi.encodeWithSignature("sleeveCount(bytes32)", pid));
        assertFalse(ok);
    }

    /// Reallocation's guarded preview is a self-call that now runs through the forwarder, still inside try/catch.
    function test_reallocationPreviewRunsThroughForwarder() public {
        ext.registerGenesisSleeve(key, address(0xA), strat, 0, 0);
        MockStrategy bad = new MockStrategy();
        bad.setMode(MockStrategy.Mode.Revert);
        ext.registerGenesisSleeve(key, address(0xB), bad, 0, 0);
        _deposit(alice, 10e18, 10e18);
        hook.settleEpoch(key);
        assertTrue(hook.reallocate(key, 4));
        assertGt(lens.sleeve(pid, 0).pos[0].liquidity, 0, "good sleeve placed");
        assertEq(lens.sleeve(pid, 1).nPos, 0, "failing sleeve stays idle");
        assertEq(lens.sleeve(pid, 1).strikes, 1, "failure recorded as a strike");
    }
}
