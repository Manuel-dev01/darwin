// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {DarwinHook} from "../../src/DarwinHook.sol";
import {DarwinExtension} from "../../src/DarwinExtension.sol";
import {DarwinState} from "../../src/modules/DarwinState.sol";
import {DarwinLens} from "../../src/periphery/DarwinLens.sol";
import {DarwinCallbackReceiver} from "../../src/reactive/DarwinCallbackReceiver.sol";
import {IOracleAdapter} from "../../src/interfaces/IOracleAdapter.sol";
import {PriceMath} from "../../src/libraries/PriceMath.sol";
import {PoolState, Sleeve, SleeveStatus, Phase} from "../../src/types/DarwinTypes.sol";

/// @notice The contracts deployed on Unichain Sepolia (deployments/1301.json), exercised on a fork of the live chain:
///         real PoolManager, real Chainlink feeds, real PoolSwapTest. Skips unless run with a chain-1301 fork.
/// @dev forge test --match-path test/fork/LiveDeployment.t.sol --fork-url $UNICHAIN_SEPOLIA_RPC_URL
contract LiveDeploymentTest is Test {
    using StateLibrary for IPoolManager;

    PoolSwapTest internal constant SWAPPER = PoolSwapTest(0x9140a78c1A137c7fF1c151EC8231272aF78a99A4);
    address internal constant PROXY = 0x775c9B990ADe401060B78D0e98684eEf8d2466C1;

    DarwinHook internal hook;
    DarwinExtension internal ext;
    DarwinLens internal lens;
    DarwinCallbackReceiver internal recv;
    IOracleAdapter internal oracle;
    IPoolManager internal pm;
    address internal rsc;
    PoolKey internal key;
    PoolId internal pid;
    address internal carol = makeAddr("carol");

    function setUp() public {
        vm.skip(block.chainid != 1301);
        string memory j = vm.readFile("deployments/1301.json");
        hook = DarwinHook(vm.parseJsonAddress(j, ".hook"));
        ext = DarwinExtension(address(hook));
        lens = DarwinLens(vm.parseJsonAddress(j, ".lens"));
        recv = DarwinCallbackReceiver(payable(vm.parseJsonAddress(j, ".receiver")));
        oracle = IOracleAdapter(vm.parseJsonAddress(j, ".oracle"));
        rsc = vm.parseJsonAddress(j, ".reactive.rsc");
        pm = hook.poolManager();
        key = PoolKey(
            Currency.wrap(vm.parseJsonAddress(j, ".currency0")),
            Currency.wrap(vm.parseJsonAddress(j, ".currency1")),
            0x800000,
            60,
            IHooks(address(hook))
        );
        pid = key.toId();
        assertEq(PoolId.unwrap(pid), vm.parseJsonBytes32(j, ".poolId"), "pool id");

        for (uint256 i; i < 2; ++i) {
            MockERC20 t = MockERC20(Currency.unwrap(i == 0 ? key.currency0 : key.currency1));
            t.mint(carol, 1e24);
            t.mint(address(this), 1e27);
            t.approve(address(SWAPPER), type(uint256).max);
            vm.prank(carol);
            t.approve(address(hook), type(uint256).max);
        }
        _finishEpoch(); // the live pool may be mid-reallocation at the fork block
        _arbToOracle();
    }

    function _finishEpoch() internal {
        for (uint256 i; i < 4 && lens.poolState(pid).phase == Phase.Reallocating; ++i) {
            hook.reallocate(key, 32);
        }
    }

    function _swapTo(uint160 target) internal {
        (uint160 cur,,,) = pm.getSlot0(pid);
        if (cur == target) return;
        SWAPPER.swap(
            key,
            SwapParams({zeroForOne: target < cur, amountSpecified: -int256(1e26), sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// Bring spot to the oracle and let a full TWAP window pass there.
    function _arbToOracle() internal {
        _swapTo(oracle.sqrtPriceX96());
        vm.warp(vm.getBlockTimestamp() + 6 minutes);
    }

    function _deposit() internal returns (uint256 shares, uint256 value) {
        uint160 p = oracle.sqrtPriceX96();
        value = PriceMath.value(1e18, 2000e6, p);
        vm.prank(carol);
        shares = hook.deposit(key, 1e18, 2000e6, 0, carol);
    }

    function test_deploymentIsWiredAsDocumented() public view {
        assertEq(uint160(address(hook)) & Hooks.ALL_HOOK_MASK, 0x38C0, "hook flags");
        assertLt(address(hook).code.length, 24_576);
        assertEq(address(lens.hook()), address(hook));
        assertEq(address(lens.poolConfig(pid).oracle), address(oracle));
        assertEq(recv.poolId(), PoolId.unwrap(pid));
        assertEq(recv.callbackProxy(), PROXY);
        assertGe(lens.poolState(pid).epochIndex, 2, "no epoch was settled live");
        Sleeve memory passive = lens.sleeve(pid, 0);
        assertEq(uint8(passive.status), uint8(SleeveStatus.Live));
        assertEq(passive.stakeShares, 0, "a stake would cap the passive expert");
    }

    /// The hook on chain is the build recorded for the deployment commit.
    function test_deployedHookHasRecordedSize() public view {
        assertEq(address(hook).code.length, vm.parseJsonUint(vm.readFile("deployments/1301.json"), ".hookBytes"));
    }

    /// INV-1 and INV-2 on the live state: claims cover the ledger and every recorded position is real.
    function test_liveStateIsSolventAndMirrored() public view {
        PoolState memory ps = lens.poolState(pid);
        (uint256 l0, uint256 l1) = (ps.buffer0, ps.buffer1);
        for (uint8 i; i < ps.sleeveCount; ++i) {
            Sleeve memory s = lens.sleeve(pid, i);
            l0 += s.idle0;
            l1 += s.idle1;
            for (uint256 k; k < s.nPos; ++k) {
                (uint128 l,,) =
                    pm.getPositionInfo(pid, address(hook), s.pos[k].tickLower, s.pos[k].tickUpper, bytes32(uint256(i)));
                assertEq(l, s.pos[k].liquidity, "position mirror");
            }
        }
        assertGe(pm.balanceOf(address(hook), key.currency0.toId()), l0);
        assertGe(pm.balanceOf(address(hook), key.currency1.toId()), l1);
    }

    function test_depositWithdrawRoundTripAgainstLiveFeeds() public {
        (uint256 shares, uint256 value) = _deposit();
        vm.prank(carol);
        (uint256 o0, uint256 o1) = hook.withdraw(key, shares, 0, 0, carol);
        uint256 back = PriceMath.value(o0, o1, oracle.sqrtPriceX96());
        assertLe(back, value, "free lunch");
        assertApproxEqRel(back, value, 0.0001e18);
    }

    /// A dead Chainlink feed stops deposits and settlement, never withdrawals.
    function test_staleFeedsCannotTrapFunds() public {
        (uint256 shares,) = _deposit();
        vm.warp(vm.getBlockTimestamp() + 3 days);
        assertFalse(oracle.isFresh());
        vm.prank(carol);
        vm.expectRevert(IOracleAdapter.StaleOracle.selector);
        hook.deposit(key, 1e18, 2000e6, 0, carol);
        vm.expectRevert(IOracleAdapter.StaleOracle.selector);
        hook.settleEpoch(key);
        vm.prank(carol);
        (uint256 o0, uint256 o1) = hook.withdraw(key, shares, 0, 0, carol);
        assertGt(o0, 0);
        assertGt(o1, 0);
    }

    /// The deployed receiver drives a full epoch on the deployed hook, inside the RSC's callback gas.
    function test_receiverDrivesAFullEpochWithinCallbackGas() public {
        uint32 index = lens.poolState(pid).epochIndex;
        uint256 endsAt = lens.poolState(pid).endsAt;
        if (vm.getBlockTimestamp() < endsAt) vm.warp(endsAt);
        _arbToOracle();
        vm.prank(PROXY);
        uint256 g = gasleft();
        recv.onEpochDue(rsc, PoolId.unwrap(pid));
        g -= gasleft();
        emit log_named_uint("onEpochDue gas", g);
        assertLt(g, 3_000_000, "settle callback above the RSC gas limit");
        for (uint256 i; i < 8 && lens.poolState(pid).phase == Phase.Reallocating; ++i) {
            vm.prank(PROXY);
            recv.onReallocate{gas: 3_000_000}(rsc, PoolId.unwrap(pid));
        }
        assertEq(lens.poolState(pid).epochIndex, index + 1);
        assertEq(uint8(lens.poolState(pid).phase), uint8(Phase.Active));
    }

    /// Only Reactive's proxy can call the receiver, and only for this RSC.
    function test_receiverRejectsEveryoneElse() public {
        vm.expectRevert("Authorized sender only");
        recv.onEpochDue(rsc, PoolId.unwrap(pid));
        vm.prank(PROXY);
        vm.expectRevert("Authorized RVM ID only");
        recv.onEpochDue(makeAddr("otherRsc"), PoolId.unwrap(pid));
    }

    function test_outsideLiquidityIsRefused() public {
        (, int24 tick,,) = pm.getSlot0(pid);
        try pm.unlock(abi.encode((tick / 60) * 60 - 600)) {
            fail("outside liquidity was accepted");
        } catch (bytes memory reason) {
            assertTrue(_contains(reason, DarwinState.NotDarwin.selector), "refused for another reason");
        }
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        int24 lo = abi.decode(data, (int24));
        pm.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: lo, tickUpper: lo + 1200, liquidityDelta: 1e10, salt: 0}), ""
        );
        return "";
    }

    /// @dev The PoolManager wraps a hook's revert; look for the inner selector.
    function _contains(bytes memory hay, bytes4 needle) internal pure returns (bool) {
        for (uint256 i; i + 4 <= hay.length; ++i) {
            if (hay[i] == needle[0] && hay[i + 1] == needle[1] && hay[i + 2] == needle[2] && hay[i + 3] == needle[3]) {
                return true;
            }
        }
        return false;
    }
}
