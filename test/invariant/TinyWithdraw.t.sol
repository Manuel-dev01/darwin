// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {DarwinTestBase} from "../utils/DarwinTestBase.sol";
import {MockStrategy} from "../utils/mocks/MockStrategy.sol";
import {PriceMath} from "../../src/libraries/PriceMath.sol";
import {PoolState} from "../../src/types/DarwinTypes.sol";

/// @notice Bunni-class rounding attack: thousands of dust-sized withdrawals (and deposits) against a vault with live
///         positions, idle claims and accrued fees. Each slice rounds separately, so any rounding in the user's favour
///         compounds. Properties: the attacker never gets back more than it put in, value per share never falls, the
///         honest LP is made whole, and claims match the ledger exactly throughout.
contract TinyWithdrawTest is DarwinTestBase {
    using StateLibrary for IPoolManager;

    uint256 internal constant STEPS = 10_000;

    PoolSwapTest internal swapper;

    function setUp() public override {
        vm.warp(1_000_000);
        super.setUp();
        swapper = new PoolSwapTest(poolManager);
        IERC20(Currency.unwrap(c0)).approve(address(swapper), type(uint256).max);
        IERC20(Currency.unwrap(c1)).approve(address(swapper), type(uint256).max);

        MockStrategy passive = new MockStrategy();
        passive.set(TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 0, 0);
        MockStrategy narrow = new MockStrategy();
        narrow.set(-300, 300, 0, 0);
        MockStrategy wide = new MockStrategy();
        wide.set(-3000, 3000, 300, 600);
        hook.registerGenesisSleeve(key, address(0xA), passive, 0, 0);
        hook.registerGenesisSleeve(key, address(0xB), narrow, 1000, 0);
        hook.registerGenesisSleeve(key, address(0xC), wide, 1000, 0);
        _deposit(alice, 1000e18 + 7, 1000e18 + 13); // odd amounts so no slice divides evenly
        hook.settleEpoch(key);
        while (!hook.reallocate(key, 6)) {}

        // accrue fees on every position, then park the price slightly off 1:1 (inside the oracle gate)
        for (uint256 i; i < 6; ++i) {
            _swapTo(TickMath.getSqrtPriceAtTick(i % 2 == 0 ? int24(37) : int24(-29)));
        }
        _swapTo(TickMath.getSqrtPriceAtTick(11));
    }

    function _swapTo(uint160 target) internal {
        (uint160 cur,,,) = poolManager.getSlot0(pid);
        if (cur == target) return;
        swapper.swap(
            key,
            SwapParams({zeroForOne: target < cur, amountSpecified: -int256(1e30), sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// What the vault would pay out for its whole supply right now (pool-price composition), at the oracle.
    function _payout() internal view returns (uint256) {
        (uint160 sqrtPool,,,) = poolManager.getSlot0(pid);
        PoolState memory ps = lens.poolState(pid);
        (uint256 t0, uint256 t1) = (ps.buffer0, ps.buffer1);
        for (uint8 i; i < ps.sleeveCount; ++i) {
            (, uint256 s0, uint256 s1) = hook.sleeveValueAt(pid, i, sqrtPool);
            t0 += s0;
            t1 += s1;
        }
        return PriceMath.value(t0, t1, oracle.price());
    }

    /// 10k dust withdrawals and deposits by an attacker, then full exits by both parties.
    /// forge-config: default.fuzz.runs = 4
    /// forge-config: ci.fuzz.runs = 4
    /// forge-config: deep.fuzz.runs = 64
    function testFuzz_tinyWithdrawals(uint256 seed, uint256 stake) public {
        vm.pauseGasMetering();
        stake = bound(stake, 1e12, 1000e18);
        uint160 p = oracle.price();
        uint256 aliceShares = _shares(alice);
        uint256 aliceFair = FullMath.mulDiv(_payout(), aliceShares, lens.poolState(pid).totalShares);

        uint256 in0 = stake;
        uint256 in1 = stake / 3;
        _deposit(bob, in0, in1);
        uint256 out0;
        uint256 out1;

        uint256 payout = _payout();
        uint256 supply = lens.poolState(pid).totalShares;
        for (uint256 i; i < STEPS; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            if (r % 5 == 0) {
                // dust deposit of one token; most of these mint zero shares and revert, which is the point
                uint256 amt = (r >> 8) % 1e6 + 1;
                bool zero = (r >> 40) % 2 == 0;
                vm.prank(bob);
                try hook.deposit(key, zero ? amt : 0, zero ? 0 : amt, 0, bob) {
                    if (zero) in0 += amt;
                    else in1 += amt;
                } catch {}
            } else {
                uint256 bal = _shares(bob);
                if (bal == 0) break;
                // 1 share up to 1e9 shares: from "every slice rounds to zero" to "some slices pay a few wei"
                uint256 s = (r >> 8) % (r % 3 == 0 ? 1e9 : 1e3) + 1;
                if (s > bal) s = bal;
                (uint256 o0, uint256 o1) = _withdraw(bob, s);
                out0 += o0;
                out1 += o1;
            }
            // value per share never falls (cross-multiplied; the view rounds each position down, so allow 8 wei)
            uint256 payoutNow = _payout();
            uint256 supplyNow = lens.poolState(pid).totalShares;
            assertGe(
                FullMath.mulDiv(payoutNow + 8, supply, 1), FullMath.mulDiv(payout, supplyNow, 1), "value per share fell"
            );
            payout = payoutNow;
            supply = supplyNow;
        }
        _assertClaimsExact();

        uint256 rest = _shares(bob);
        if (rest > 0) {
            (uint256 o0, uint256 o1) = _withdraw(bob, rest);
            out0 += o0;
            out1 += o1;
        }
        assertLe(PriceMath.value(out0, out1, p), PriceMath.value(in0, in1, p), "attacker profited");

        (uint256 a0, uint256 a1) = _withdraw(alice, aliceShares);
        // alice gets her pre-attack fair value back, less at most what the 1e6 virtual shares keep (and view rounding)
        uint256 virtualKeep = FullMath.mulDiv(aliceFair, 1e6, aliceShares) + 1;
        assertGe(PriceMath.value(a0, a1, p) + virtualKeep + 16, aliceFair, "honest LP lost value");
        _assertClaimsExact();
        vm.resumeGasMetering();
    }

    function _assertClaimsExact() internal view {
        (uint256 l0, uint256 l1) = _ledger();
        assertEq(_claims(c0), l0, "claims0 != ledger0");
        assertEq(_claims(c1), l1, "claims1 != ledger1");
    }
}
