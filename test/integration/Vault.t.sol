// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {DarwinTestBase} from "../utils/DarwinTestBase.sol";
import {DarwinStorage} from "../../src/modules/DarwinStorage.sol";
import {ShareMath} from "../../src/libraries/ShareMath.sol";
import {PriceMath} from "../../src/libraries/PriceMath.sol";
import {IOracleAdapter} from "../../src/interfaces/IOracleAdapter.sol";

/// @notice Deposit (oracle-priced, buffered) and in-kind withdraw. Position fee splits are covered once sleeves
///         place liquidity (SleeveModule tests).
contract VaultTest is DarwinTestBase {
    function test_firstDepositMintsValueTimesVirtualShares() public {
        uint256 s = _deposit(alice, 10e18, 30e18);
        // price 1:1 -> value = 40e18
        assertEq(s, 40e18 * ShareMath.VIRTUAL_SHARES);
        assertEq(_shares(alice), s);
        assertEq(hook.poolState(pid).totalShares, s);
        assertEq(hook.totalSupply(hook.shareId(pid)), s);
        assertEq(hook.poolState(pid).buffer0, 10e18);
        assertEq(hook.poolState(pid).buffer1, 30e18);
        assertEq(_claims(c0), 10e18);
        assertEq(_claims(c1), 30e18);
    }

    function test_depositWithdrawRoundTripExact() public {
        uint256 a0 = 123_456_789_012_345_678;
        uint256 a1 = 987_654_321;
        uint256 b0 = _bal(c0, alice);
        uint256 b1 = _bal(c1, alice);
        uint256 s = _deposit(alice, a0, a1);
        (uint256 o0, uint256 o1) = _withdraw(alice, s);

        // exact: each component is floor(amount * s / (s + V))
        assertEq(o0, ShareMath.portion(a0, s, s));
        assertEq(o1, ShareMath.portion(a1, s, s));
        // no free lunch, and the rounding loss is bounded by the virtual offset
        assertLe(o0, a0);
        assertLe(o1, a1);
        assertLe(a0 - o0, a0 * ShareMath.VIRTUAL_SHARES / (s + ShareMath.VIRTUAL_SHARES) + 1);
        assertEq(_bal(c0, alice), b0 - a0 + o0);
        assertEq(_bal(c1, alice), b1 - a1 + o1);
        // the dust stays in the vault, fully backed by claims
        assertEq(_shares(alice), 0);
        assertEq(hook.poolState(pid).totalShares, 0);
        assertEq(_claims(c0), a0 - o0);
        assertEq(_claims(c1), a1 - o1);
        _assertClaimSolvency();
    }

    function test_secondDepositorIsProRata() public {
        uint256 sa = _deposit(alice, 50e18, 50e18);
        uint256 sb = _deposit(bob, 25e18, 25e18);
        // bob brought half of alice's value; floor rounding can only shave bob
        assertLe(sb, sa / 2);
        assertGe(sb + 1e6, sa / 2);
        (uint256 o0, uint256 o1) = _withdraw(bob, sb);
        assertLe(o0, 25e18);
        assertLe(o1, 25e18);
        _assertClaimSolvency();
    }

    function test_erc20MovesOnlyAtDepositAndWithdraw() public {
        vm.recordLogs();
        uint256 s = _deposit(alice, 1e18, 1e18);
        assertEq(_countErc20Transfers(vm.getRecordedLogs()), 2, "deposit: one transfer per token");
        vm.recordLogs();
        _withdraw(alice, s);
        assertEq(_countErc20Transfers(vm.getRecordedLogs()), 2, "withdraw: one transfer per token");
    }

    function test_singleSidedDepositPricedAtOracle() public {
        // oracle and pool at price 1 -> 1 token0 is worth 1 token1
        uint256 s0 = _deposit(alice, 1e18, 0);
        uint256 s1 = _deposit(bob, 0, 1e18);
        assertApproxEqAbs(s0, s1, 1e6 + 1);
    }

    function test_depositRevertsWhenOracleStale() public {
        oracle.setFresh(false);
        vm.prank(alice);
        vm.expectRevert(IOracleAdapter.StaleOracle.selector);
        hook.deposit(key, 1e18, 1e18, 0, alice);
    }

    /// Oracle failure can't trap funds: withdrawals never read the oracle.
    function test_withdrawWorksWhenOracleStale() public {
        uint256 s = _deposit(alice, 1e18, 2e18);
        oracle.setFresh(false);
        (uint256 o0, uint256 o1) = _withdraw(alice, s);
        assertEq(o0, ShareMath.portion(1e18, s, s));
        assertEq(o1, ShareMath.portion(2e18, s, s));
    }

    function test_depositRevertsWhenPoolDeviatesFromOracle() public {
        // oracle says price = 1.01 (100 bps), max deviation is 50 bps
        oracle.set(TickMath.getSqrtPriceAtTick(100));
        vm.prank(alice);
        vm.expectRevert();
        hook.deposit(key, 1e18, 1e18, 0, alice);
        // 20 ticks = ~20 bps: allowed
        oracle.set(TickMath.getSqrtPriceAtTick(20));
        _deposit(alice, 1e18, 1e18);
    }

    function test_depositSlippageReverts() public {
        vm.prank(alice);
        vm.expectRevert(DarwinStorage.Slippage.selector);
        hook.deposit(key, 1e18, 0, type(uint256).max, alice);
    }

    function test_depositZeroReverts() public {
        vm.prank(alice);
        vm.expectRevert(DarwinStorage.ZeroAmount.selector);
        hook.deposit(key, 0, 0, 0, alice);
    }

    function test_withdrawMoreThanBalanceReverts() public {
        uint256 s = _deposit(alice, 1e18, 1e18);
        vm.prank(bob);
        vm.expectRevert(DarwinStorage.InsufficientShares.selector);
        hook.withdraw(key, s, 0, 0, bob);
        vm.prank(alice);
        vm.expectRevert(DarwinStorage.InsufficientShares.selector);
        hook.withdraw(key, s + 1, 0, 0, alice);
    }

    function test_withdrawSlippageReverts() public {
        uint256 s = _deposit(alice, 1e18, 1e18);
        vm.prank(alice);
        vm.expectRevert(DarwinStorage.Slippage.selector);
        hook.withdraw(key, s, 1e18, 0, alice);
    }

    function test_withdrawToOtherRecipient() public {
        uint256 s = _deposit(alice, 1e18, 1e18);
        uint256 before = _bal(c0, bob);
        vm.prank(alice);
        hook.withdraw(key, s, 0, 0, bob);
        assertEq(_bal(c0, bob), before + ShareMath.portion(1e18, s, s));
    }

    /// Shares are ERC-6909 and transferable; the new holder can withdraw.
    function test_sharesTransferable() public {
        uint256 s = _deposit(alice, 1e18, 1e18);
        uint256 id = hook.shareId(pid);
        vm.prank(alice);
        hook.transfer(bob, id, s);
        (uint256 o0,) = _withdraw(bob, s);
        assertEq(o0, ShareMath.portion(1e18, s, s));
    }

    /// Bunni class (short form; the 10k-iteration version runs with the invariant suite).
    function test_repeatedTinyWithdrawalsCannotExtract() public {
        _deposit(bob, 100e18, 100e18);
        uint256 s = _deposit(alice, 1e18, 1e18);
        uint256 got0;
        uint256 got1;
        uint256 left = s;
        uint256 chunk = s / 500 + 1;
        for (uint256 i; i < 500 && left > 0; ++i) {
            uint256 w = chunk < left ? chunk : left;
            (uint256 o0, uint256 o1) = _withdraw(alice, w);
            got0 += o0;
            got1 += o1;
            left -= w;
        }
        assertLe(got0, 1e18);
        assertLe(got1, 1e18);
        _assertClaimSolvency();
    }

    function testFuzz_roundTripNeverProfits(uint256 a0, uint256 a1, uint256 b0, uint256 b1, int24 tick) public {
        tick = int24(bound(tick, -20, 20)); // oracle within the 50 bps band of the pool's 1:1 price
        oracle.set(TickMath.getSqrtPriceAtTick(tick));
        a0 = bound(a0, 0, 1e27);
        a1 = bound(a1, 0, 1e27);
        b0 = bound(b0, 1e6, 1e27);
        b1 = bound(b1, 1e6, 1e27);
        vm.assume(a0 + a1 > 1e6);
        _deposit(bob, b0, b1);
        uint256 s = _deposit(alice, a0, a1);
        (uint256 o0, uint256 o1) = _withdraw(alice, s);
        // In kind, alice may receive a different token mix than she brought (bob's mix differs), but the
        // value at the oracle never increases through a round trip (+1 wei for the floor on each side).
        uint160 sp = TickMath.getSqrtPriceAtTick(tick);
        assertLe(PriceMath.value(o0, o1, sp), PriceMath.value(a0, a1, sp) + 1);
        _assertClaimSolvency();
    }

    function testFuzz_partialWithdrawsSumToAtMostDeposit(uint256 a, uint8 parts) public {
        a = bound(a, 1e9, 1e27);
        parts = uint8(bound(parts, 1, 40));
        _deposit(bob, 7e18, 3e18);
        uint256 s = _deposit(alice, a, a);
        uint256 t0;
        uint256 t1;
        uint256 left = s;
        for (uint256 i; i < parts; ++i) {
            uint256 w = i == parts - 1 ? left : s / parts;
            if (w == 0) continue;
            (uint256 o0, uint256 o1) = _withdraw(alice, w);
            t0 += o0;
            t1 += o1;
            left -= w;
        }
        // value at the oracle (price 1) never exceeds what alice put in
        assertLe(t0 + t1, 2 * a + parts);
        _assertClaimSolvency();
    }

    /// When every depositor brings the same mix, in-kind exits return at most each token deposited.
    function testFuzz_sameMixRoundTripPerToken(uint256 a, uint256 b) public {
        a = bound(a, 1e9, 1e27);
        b = bound(b, 1e9, 1e27);
        _deposit(bob, b, 2 * b);
        uint256 s = _deposit(alice, a, 2 * a);
        (uint256 o0, uint256 o1) = _withdraw(alice, s);
        assertLe(o0, a);
        assertLe(o1, 2 * a);
    }

    function test_withdrawUninitializedPoolReverts() public {
        key.tickSpacing = 10;
        vm.prank(alice);
        vm.expectRevert(DarwinStorage.PoolNotInitialized.selector);
        hook.withdraw(key, 1, 0, 0, alice);
    }

    function test_depositUninitializedPoolReverts() public {
        key.tickSpacing = 10;
        vm.prank(alice);
        vm.expectRevert(DarwinStorage.PoolNotInitialized.selector);
        hook.deposit(key, 1, 1, 0, alice);
    }

    function test_navAtCountsBuffer() public {
        _deposit(alice, 2e18, 3e18);
        assertEq(hook.navAt(pid, Constants.SQRT_PRICE_1_1), 5e18);
        assertEq(hook.navAt(pid, Constants.SQRT_PRICE_4_1), 3e18 + 8e18);
    }

    function _unused(Vm.Log[] memory) internal pure {}
}
