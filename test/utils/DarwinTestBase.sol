// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {BaseTest} from "./BaseTest.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {DarwinHook} from "../../src/DarwinHook.sol";
import {DarwinExtension} from "../../src/DarwinExtension.sol";
import {DarwinLens} from "../../src/periphery/DarwinLens.sol";
import {PoolConfig} from "../../src/types/DarwinTypes.sol";
import {IOracleAdapter} from "../../src/interfaces/IOracleAdapter.sol";

/// @notice Deploys a PoolManager, a DarwinHook at a 0x38C0-flagged address, a mock oracle and one Darwin pool.
abstract contract DarwinTestBase is BaseTest {
    using PoolIdLibrary for PoolKey;

    uint160 internal constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
    );
    bytes32 internal constant ERC20_TRANSFER = keccak256("Transfer(address,address,uint256)");

    DarwinHook internal hook;
    /// @dev The hook's address, typed for the functions that run in `DarwinExtension` (configuration, registration, views).
    DarwinExtension internal ext;
    DarwinLens internal lens;
    MockOracle internal oracle;
    Currency internal c0;
    Currency internal c1;
    PoolKey internal key;
    PoolId internal pid;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function setUp() public virtual {
        deployArtifactsAndLabel();
        (c0, c1) = deployCurrencyPair();
        oracle = new MockOracle(Constants.SQRT_PRICE_1_1);

        address hookAddr = address(FLAGS ^ (0x4444 << 144));
        DarwinExtension impl = new DarwinExtension(poolManager);
        deployCodeTo(_hookArtifact(), abi.encode(poolManager, address(this), address(impl)), hookAddr);
        hook = DarwinHook(hookAddr);
        ext = DarwinExtension(hookAddr);
        lens = new DarwinLens(hookAddr);
        vm.label(hookAddr, "DarwinHook");

        key = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(hookAddr));
        pid = key.toId();
        ext.configurePool(key, _poolConfig());
        poolManager.initialize(key, Constants.SQRT_PRICE_1_1);

        _fund(alice);
        _fund(bob);
    }

    /// @dev Integration suites that need ledger shortcuts deploy the harness instead.
    function _hookArtifact() internal pure virtual returns (string memory) {
        return "DarwinHook.sol:DarwinHook";
    }

    /// @dev The config `setUp` registers; suites override it to change one parameter.
    function _poolConfig() internal view virtual returns (PoolConfig memory) {
        return defaultConfig(oracle);
    }

    function defaultConfig(IOracleAdapter o) internal pure returns (PoolConfig memory) {
        return PoolConfig({
            oracle: o,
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

    function _fund(address who) internal {
        MockERC20(Currency.unwrap(c0)).mint(who, 1e30);
        MockERC20(Currency.unwrap(c1)).mint(who, 1e30);
        vm.startPrank(who);
        IERC20(Currency.unwrap(c0)).approve(address(hook), type(uint256).max);
        IERC20(Currency.unwrap(c1)).approve(address(hook), type(uint256).max);
        vm.stopPrank();
    }

    function _bal(Currency c, address who) internal view returns (uint256) {
        return IERC20(Currency.unwrap(c)).balanceOf(who);
    }

    function _claims(Currency c) internal view returns (uint256) {
        return poolManager.balanceOf(address(hook), c.toId());
    }

    function _shares(address who) internal view returns (uint256) {
        return hook.balanceOf(who, hook.shareId(pid));
    }

    function _deposit(address who, uint256 a0, uint256 a1) internal returns (uint256 shares) {
        vm.prank(who);
        shares = hook.deposit(key, a0, a1, 0, who);
    }

    function _withdraw(address who, uint256 shares) internal returns (uint256 o0, uint256 o1) {
        vm.prank(who);
        (o0, o1) = hook.withdraw(key, shares, 0, 0, who);
    }

    function _countErc20Transfers(Vm.Log[] memory logs) internal pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == ERC20_TRANSFER) n++;
        }
    }

    /// INV-1 (partial, D2): hook claim balance >= internal ledger (buffer + idle).
    function _assertClaimSolvency() internal view {
        (uint256 l0, uint256 l1) = _ledger();
        assertGe(_claims(c0), l0, "INV-1 token0");
        assertGe(_claims(c1), l1, "INV-1 token1");
    }

    /// Ledger = buffer + every sleeve's idle claims (positions are held by the PoolManager, not as claims).
    function _ledger() internal view returns (uint256 l0, uint256 l1) {
        l0 = lens.poolState(pid).buffer0;
        l1 = lens.poolState(pid).buffer1;
        uint8 n = lens.poolState(pid).sleeveCount;
        for (uint8 i; i < n; ++i) {
            l0 += lens.sleeve(pid, i).idle0;
            l1 += lens.sleeve(pid, i).idle1;
        }
    }
}
