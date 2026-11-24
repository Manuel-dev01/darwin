// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {DarwinTestBase} from "../utils/DarwinTestBase.sol";
import {MockStrategy} from "../utils/mocks/MockStrategy.sol";
import {DarwinCallbackReceiver} from "../../src/reactive/DarwinCallbackReceiver.sol";
import {Phase} from "../../src/types/DarwinTypes.sol";

/// @notice The worst-case pool, 8 live sleeves (base + limit each) and 4 probation sleeves, must still run an epoch
///         inside the RSC's 3,000,000-gas callbacks; otherwise unattended epochs would stop as the pool fills.
contract EpochGasTest is DarwinTestBase {
    using StateLibrary for IPoolManager;

    address internal constant PROXY = 0x775c9B990ADe401060B78D0e98684eEf8d2466C1;
    uint256 internal constant CALLBACK_GAS = 3_000_000;
    address internal rsc = makeAddr("rsc");
    PoolSwapTest internal swapper;
    DarwinCallbackReceiver internal recv;
    uint256 internal clock = 1_000_000;

    function setUp() public override {
        vm.warp(clock);
        super.setUp();
        swapper = new PoolSwapTest(poolManager);
        IERC20(Currency.unwrap(c0)).approve(address(swapper), type(uint256).max);
        IERC20(Currency.unwrap(c1)).approve(address(swapper), type(uint256).max);
        _deposit(alice, 1000e18, 1000e18);
        for (uint256 i; i < 8; ++i) {
            MockStrategy s = new MockStrategy();
            int24 w = int24(int256(i)) * 120 + 300;
            if (i == 0) s.set(TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 0, 0);
            else s.set(-w, w, 60, 60 + w);
            ext.registerGenesisSleeve(key, address(uint160(0xA0 + i)), s, 1000, 0);
        }
        for (uint256 i; i < 4; ++i) {
            MockStrategy s = new MockStrategy();
            s.set(-240 - int24(int256(i)) * 60, 240, 0, 0);
            uint128 stake = uint128(_shares(alice) / 50);
            vm.prank(alice);
            ext.registerSleeve(key, s, 1000, stake);
        }
        hook.settleEpoch(key);
        while (!hook.reallocate(key, 8)) {}
        recv = new DarwinCallbackReceiver(PROXY, address(hook), key, rsc);
        vm.deal(PROXY, 1 ether);
    }

    function _swapTo(int24 tick) internal {
        uint160 target = TickMath.getSqrtPriceAtTick(tick);
        (uint160 cur,,,) = poolManager.getSlot0(pid);
        swapper.swap(
            key,
            SwapParams({zeroForOne: target < cur, amountSpecified: -int256(1e30), sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// forge-config: default.isolate = true
    function test_fullPoolEpochFitsCallbackGas() public {
        for (uint256 i; i < 8; ++i) {
            _swapTo(i % 2 == 0 ? int24(200) : int24(-200));
        }
        _swapTo(int24(3));
        clock = uint256(lens.poolState(pid).endsAt) + 6 minutes;
        vm.warp(clock);

        vm.prank(PROXY);
        recv.onEpochDue(rsc, PoolId.unwrap(pid));
        uint256 worst = vm.snapshotGasLastCall("fullPool_onEpochDue");
        emit log_named_uint("onEpochDue (settle + first batch)", worst);
        assertEq(uint8(lens.poolState(pid).phase), uint8(Phase.Reallocating), "settle did not land");
        assertEq(recv.reallocs(), 1, "first reallocation batch did not land");
        uint256 n;
        while (lens.poolState(pid).phase == Phase.Reallocating) {
            vm.prank(PROXY);
            recv.onReallocate(rsc, PoolId.unwrap(pid));
            uint256 g = vm.lastCallGas().gasTotalUsed;
            emit log_named_uint("onReallocate", g);
            if (g > worst) worst = g;
            assertLt(++n, 12, "reallocation did not finish");
        }
        assertEq(lens.poolState(pid).epochIndex, 2);
        assertLt(worst, CALLBACK_GAS, "a callback exceeds the RSC gas limit");
    }
}
