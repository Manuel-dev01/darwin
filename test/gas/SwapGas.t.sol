// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";

import {DarwinTestBase} from "../utils/DarwinTestBase.sol";
import {EasyPosm} from "../utils/libraries/EasyPosm.sol";
import {MockStrategy} from "../utils/mocks/MockStrategy.sol";
import {Sleeve} from "../../src/types/DarwinTypes.sol";

/// @notice Swap-path overhead of the Darwin hook against a hookless pool holding the same three ranges with the same
///         liquidity. Writes `snapshots/SwapGasTest.json`.
/// @dev Cases: a new block (tape write, first pass over the ring = zero-to-nonzero SSTORE), a new block once the ring
///      has wrapped (steady state), a second swap in a block (tape no-op), and a swap that crosses a sleeve boundary
///      (sentinel cold path: announce + recompute), each next to the same swap on the hookless pool.
contract SwapGasTest is DarwinTestBase {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;
    using EasyPosm for IPositionManager;

    uint256 internal constant T0 = 1_000_000;

    PoolSwapTest internal swapper;
    PoolKey internal vanilla;
    uint256 internal t;

    function setUp() public override {
        vm.warp(T0);
        super.setUp();
        t = T0;
        swapper = new PoolSwapTest(poolManager);
        IERC20(Currency.unwrap(c0)).approve(address(swapper), type(uint256).max);
        IERC20(Currency.unwrap(c1)).approve(address(swapper), type(uint256).max);

        int24[3] memory lo = [TickMath.minUsableTick(60), int24(-300), int24(-3000)];
        int24[3] memory hi = [TickMath.maxUsableTick(60), int24(300), int24(3000)];
        for (uint256 i; i < 3; ++i) {
            MockStrategy m = new MockStrategy();
            m.set(lo[i], hi[i], 0, 0);
            hook.registerGenesisSleeve(key, address(uint160(0xA + i)), m, 0, 0);
        }
        _deposit(alice, 1000e18, 1000e18);
        hook.settleEpoch(key);
        while (!hook.reallocate(key, 6)) {}

        vanilla = PoolKey(c0, c1, 3000, 60, IHooks(address(0)));
        poolManager.initialize(vanilla, Constants.SQRT_PRICE_1_1);
        for (uint8 i; i < 3; ++i) {
            Sleeve memory s = lens.sleeve(pid, i);
            positionManager.mint(
                vanilla,
                lo[i],
                hi[i],
                s.pos[0].liquidity,
                type(uint256).max,
                type(uint256).max,
                address(this),
                block.timestamp,
                ""
            );
        }
    }

    function _swap(PoolKey memory k, bool zeroForOne) internal {
        swapper.swap(
            k,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -1e15,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _swapToTick(PoolKey memory k, int24 tick) internal {
        uint160 target = TickMath.getSqrtPriceAtTick(tick);
        (uint160 cur,,,) = poolManager.getSlot0(k.toId());
        swapper.swap(
            k,
            SwapParams({zeroForOne: target < cur, amountSpecified: -int256(1e30), sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// @dev Gas of the swap call itself (in isolate mode: its own transaction, cold storage).
    function _measure(string memory name, PoolKey memory k, bool zeroForOne) internal returns (uint256) {
        _swap(k, zeroForOne);
        return vm.snapshotGasLastCall(name);
    }

    /// forge-config: default.isolate = true
    function test_gas_swapOverhead() public {
        vm.warp(t += 12);
        uint256 vNew = _measure("swap_vanilla_newBlock", vanilla, true);
        uint256 dFirst = _measure("swap_darwin_newBlock_firstPass", key, true);
        uint256 vSame = _measure("swap_vanilla_sameBlock", vanilla, false);
        uint256 dSame = _measure("swap_darwin_sameBlock", key, false);

        // wrap the ring once so every slot is already nonzero
        for (uint256 i; i < 1024; ++i) {
            vm.warp(t += 1);
            _swap(key, i % 2 == 0);
        }
        vm.warp(t += 12);
        uint256 vSteady = _measure("swap_vanilla_steady", vanilla, true);
        uint256 dSteady = _measure("swap_darwin_newBlock_steady", key, true);

        console2.log("new block, first ring pass: vanilla / darwin", vNew, dFirst);
        console2.log("same block:                 vanilla / darwin", vSame, dSame);
        console2.log("new block, steady state:    vanilla / darwin", vSteady, dSteady);
        // bounded hot path, all-cold transactions: two hook calls, one tape write per block, the sentinel and
        // epoch slot reads
        assertLt(dSteady, vSteady + 30_000, "steady-state overhead");
        assertLt(dSame, vSame + 20_000, "same-block overhead");
        assertLt(dFirst, vNew + 50_000, "first-pass overhead");
    }

    /// forge-config: default.isolate = true
    function test_gas_sentinelCross() public {
        vm.warp(t += 12);
        _swapToTick(vanilla, 310);
        uint256 v = vm.snapshotGasLastCall("cross_vanilla");
        _swapToTick(key, 310);
        uint256 d = vm.snapshotGasLastCall("cross_darwin_announce");
        console2.log("cross to tick 310: vanilla / darwin (announce + recompute)", v, d);
        assertLt(d, v + 100_000, "cross overhead");
    }
}
