// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {BaseTest} from "../utils/BaseTest.sol";
import {MockAggregator} from "../utils/mocks/MockAggregator.sol";
import {DarwinHook} from "../../src/DarwinHook.sol";
import {DarwinExtension} from "../../src/DarwinExtension.sol";
import {ChainlinkOracleAdapter} from "../../src/oracle/ChainlinkOracleAdapter.sol";
import {AggregatorV3Interface} from "../../src/interfaces/AggregatorV3Interface.sol";
import {IOracleAdapter} from "../../src/interfaces/IOracleAdapter.sol";
import {PoolConfig} from "../../src/types/DarwinTypes.sol";
import {PriceMath} from "../../src/libraries/PriceMath.sol";
import {ShareMath} from "../../src/libraries/ShareMath.sol";

/// @notice The hook end to end with the real ChainlinkOracleAdapter on a WETH(18)/USDC(6) pool at 1,800 USD,
///         in whichever token order the addresses produce.
contract ChainlinkVaultTest is BaseTest {
    using PoolIdLibrary for PoolKey;

    uint160 internal constant FLAGS = uint160(0x38C0);

    DarwinHook internal hook;
    DarwinExtension internal ext;
    ChainlinkOracleAdapter internal adapter;
    MockAggregator internal ethUsd;
    MockAggregator internal usdcUsd;
    MockERC20 internal weth;
    MockERC20 internal usdc;
    PoolKey internal key;
    PoolId internal pid;
    bool internal wethIs0;
    address internal alice = makeAddr("alice");

    function setUp() public {
        vm.warp(1_000_000);
        deployArtifactsAndLabel();
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        wethIs0 = address(weth) < address(usdc);
        ethUsd = new MockAggregator(8);
        usdcUsd = new MockAggregator(8);
        ethUsd.setAnswer(1800e8);
        usdcUsd.setAnswer(1e8);

        (AggregatorV3Interface f0, AggregatorV3Interface f1, uint8 d0, uint8 d1) = wethIs0
            ? (AggregatorV3Interface(address(ethUsd)), AggregatorV3Interface(address(usdcUsd)), uint8(18), uint8(6))
            : (AggregatorV3Interface(address(usdcUsd)), AggregatorV3Interface(address(ethUsd)), uint8(6), uint8(18));
        // per-feed staleness: ETH/USD moves on deviation, USDC/USD sits near its 24 h heartbeat
        uint256 age0 = wethIs0 ? 1 hours : 26 hours;
        uint256 age1 = wethIs0 ? 26 hours : 1 hours;
        adapter = new ChainlinkOracleAdapter(f0, f1, d0, d1, age0, age1, AggregatorV3Interface(address(0)), 0);

        address hookAddr = address(FLAGS ^ (0x4444 << 144));
        DarwinExtension impl = new DarwinExtension(poolManager);
        deployCodeTo("DarwinHook.sol:DarwinHook", abi.encode(poolManager, address(this), address(impl)), hookAddr);
        hook = DarwinHook(hookAddr);
        ext = DarwinExtension(hookAddr);

        (Currency c0, Currency c1) = wethIs0
            ? (Currency.wrap(address(weth)), Currency.wrap(address(usdc)))
            : (Currency.wrap(address(usdc)), Currency.wrap(address(weth)));
        key = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(hookAddr));
        pid = key.toId();
        ext.configurePool(key, _config());
        poolManager.initialize(key, adapter.sqrtPriceX96()); // start the pool at the oracle price

        weth.mint(alice, 1000e18);
        usdc.mint(alice, 10_000_000e6);
        vm.startPrank(alice);
        weth.approve(hookAddr, type(uint256).max);
        usdc.approve(hookAddr, type(uint256).max);
        vm.stopPrank();
    }

    function _config() internal view returns (PoolConfig memory) {
        return PoolConfig({
            oracle: IOracleAdapter(address(adapter)),
            epochLength: 1 hours,
            maxOracleDevBps: 50,
            floorBps: 500,
            etaWad: 0.2e18,
            rhoBps: 10,
            capacityMultiple: 20,
            maxLive: 8,
            maxProbation: 4,
            probationEpochs: 24,
            initialFee: 3000,
            minFee: 100,
            maxFee: 10_000,
            minStakeBps: 10,
            minWidth: 120,
            maxWidth: 20_000,
            maxOffset: 1200,
            minRebalanceInterval: 5 minutes,
            maxValueLossBps: 50,
            remainderWidth: 0
        });
    }

    function _amounts(uint256 wethAmt, uint256 usdcAmt) internal view returns (uint256 a0, uint256 a1) {
        (a0, a1) = wethIs0 ? (wethAmt, usdcAmt) : (usdcAmt, wethAmt);
    }

    /// 1 WETH + 1,800 USDC is worth 3,600 USD whichever token is token0.
    function test_depositPricedByChainlink() public {
        (uint256 a0, uint256 a1) = _amounts(1e18, 1800e6);
        vm.prank(alice);
        uint256 shares = hook.deposit(key, a0, a1, 0, alice);
        uint160 sp = adapter.sqrtPriceX96();
        uint256 nav = ext.navAt(pid, sp);
        // NAV is in token1 raw units: 3,600 USDC (6 dec) or 2 WETH (18 dec)
        uint256 expected = wethIs0 ? 3600e6 : 2e18;
        assertApproxEqRel(nav, expected, 1e9); // within 1e-9 relative (sqrt rounding)
        assertEq(shares, ShareMath.sharesForValue(PriceMath.value(a0, a1, sp), 0, 0));
    }

    function test_staleUsdcFeedPausesDepositsButNotWithdrawals() public {
        (uint256 a0, uint256 a1) = _amounts(1e18, 1800e6);
        vm.prank(alice);
        uint256 shares = hook.deposit(key, a0, a1, 0, alice);
        vm.warp(block.timestamp + 27 hours); // past the 26 h USDC/USD window
        assertFalse(adapter.isFresh());
        vm.prank(alice);
        vm.expectRevert(IOracleAdapter.StaleOracle.selector);
        hook.deposit(key, a0, a1, 0, alice);
        vm.prank(alice);
        (uint256 o0, uint256 o1) = hook.withdraw(key, shares, 0, 0, alice);
        assertEq(o0, ShareMath.portion(a0, shares, shares));
        assertEq(o1, ShareMath.portion(a1, shares, shares));
    }

    function test_ethMoveBeyondBandPausesDeposits() public {
        ethUsd.setAnswer(1900e8); // +5.6% while the pool stays at 1,800
        (uint256 a0, uint256 a1) = _amounts(1e18, 1800e6);
        vm.prank(alice);
        vm.expectPartialRevert(PriceMath.PriceDeviation.selector);
        hook.deposit(key, a0, a1, 0, alice);
    }

    function test_poolStartsAtOracleTick() public view {
        uint160 sp = adapter.sqrtPriceX96();
        int24 t = TickMath.getTickAtSqrtPrice(sp);
        // P_raw = 1800 * 1e6 / 1e18 = 1.8e-9 -> tick ~ -201,365; reversed orientation -> ~ +201,364
        if (wethIs0) assertApproxEqAbs(int256(t), -201_365, 1);
        else assertApproxEqAbs(int256(t), 201_364, 1);
    }
}
