// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {Ownable} from "solady/auth/Ownable.sol";

import {DarwinTestBase} from "../utils/DarwinTestBase.sol";
import {EasyPosm} from "../utils/libraries/EasyPosm.sol";
import {ExternalLP} from "../utils/mocks/ExternalLP.sol";
import {DarwinStorage} from "../../src/modules/DarwinStorage.sol";
import {PoolConfig, Phase} from "../../src/types/DarwinTypes.sol";

/// @notice Hook permissions, pool initialization rules and exclusivity.
contract HookCoreTest is DarwinTestBase {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;
    using EasyPosm for IPositionManager;

    function test_addressCarriesFlags0x38C0() public view {
        assertEq(uint160(address(hook)) & 0x3FFF, 0x38C0);
    }

    function test_afterInitializeSetsDynamicFee() public view {
        (,,, uint24 lpFee) = poolManager.getSlot0(pid);
        assertEq(lpFee, 3000);
        assertTrue(hook.poolState(pid).initialized);
        assertEq(uint8(hook.poolState(pid).phase), uint8(Phase.Active));
        assertEq(hook.poolState(pid).endsAt, block.timestamp + 1 hours);
    }

    function test_initializeUnconfiguredPoolReverts() public {
        PoolKey memory k2 = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        vm.expectRevert();
        poolManager.initialize(k2, Constants.SQRT_PRICE_1_1);
    }

    function test_initializeStaticFeePoolReverts() public {
        PoolKey memory k2 = PoolKey(c0, c1, 3000, 60, IHooks(address(hook)));
        vm.expectRevert();
        poolManager.initialize(k2, Constants.SQRT_PRICE_1_1);
    }

    function test_configureRejectsStaticFee() public {
        PoolKey memory k2 = PoolKey(c0, c1, 3000, 60, IHooks(address(hook)));
        vm.expectRevert(DarwinStorage.NotDynamicFee.selector);
        hook.configurePool(k2, defaultConfig(oracle));
    }

    function test_configureRejectsOtherHook() public {
        PoolKey memory k2 = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(address(0xBEEF)));
        vm.expectRevert(DarwinStorage.WrongHook.selector);
        hook.configurePool(k2, defaultConfig(oracle));
    }

    function test_configureRejectsInitializedPool() public {
        vm.expectRevert(DarwinStorage.PoolAlreadyInitialized.selector);
        hook.configurePool(key, defaultConfig(oracle));
    }

    function test_configureRejectsBadConfig() public {
        PoolKey memory k2 = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        PoolConfig memory cfg = defaultConfig(oracle);
        cfg.maxOracleDevBps = 0;
        vm.expectRevert(DarwinStorage.InvalidConfig.selector);
        hook.configurePool(k2, cfg);
        cfg = defaultConfig(oracle);
        cfg.initialFee = 1_000_001;
        vm.expectRevert(DarwinStorage.InvalidConfig.selector);
        hook.configurePool(k2, cfg);
        cfg = defaultConfig(oracle);
        cfg.maxLive = 9;
        vm.expectRevert(DarwinStorage.InvalidConfig.selector);
        hook.configurePool(k2, cfg);
    }

    function test_configureOnlyOwner() public {
        PoolKey memory k2 = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        vm.prank(alice);
        vm.expectRevert(Ownable.Unauthorized.selector);
        hook.configurePool(k2, defaultConfig(oracle));
    }

    /// External liquidity is impossible: a direct PoolManager add hits beforeAddLiquidity and reverts.
    function test_externalAddLiquidityRevertsDirect() public {
        ExternalLP lp = new ExternalLP(poolManager);
        vm.expectRevert();
        lp.add(key, -600, 600, 1e18);
        assertEq(poolManager.getLiquidity(pid), 0);
    }

    /// Same through the canonical PositionManager.
    function test_externalAddLiquidityRevertsPositionManager() public {
        try this.mintViaPositionManager() {
            fail();
        } catch {}
        assertEq(poolManager.getLiquidity(pid), 0);
    }

    function mintViaPositionManager() external {
        positionManager.mint(
            key, -600, 600, 1e18, type(uint256).max, type(uint256).max, address(this), block.timestamp, ""
        );
    }

    function test_unlockCallbackOnlyPoolManager() public {
        vm.expectRevert();
        hook.unlockCallback(abi.encode(uint8(1), bytes("")));
    }

    function test_unknownUnlockActionReverts() public {
        vm.prank(address(poolManager));
        vm.expectRevert(DarwinStorage.UnknownAction.selector);
        hook.unlockCallback(abi.encode(uint8(99), bytes("")));
    }
}
