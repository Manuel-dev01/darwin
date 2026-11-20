// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

import {DarwinCallbackReceiver} from "../src/reactive/DarwinCallbackReceiver.sol";
import {IReactiveReserves} from "../src/reactive/IReactiveSystem.sol";

/// @title DeployReceiverScript
/// @notice Deploys DarwinCallbackReceiver on Unichain Sepolia (1301) and funds its reserves at the callback proxy.
/// @dev Step 1 of the Reactive runbook; DeployReactive.s.sol (Lasna) is step 2.
///
///      The receiver must authorize the RSC's **address** as its RVM id. Either pass it precomputed:
///      - `RSC_ID=<address>`, from `cast compute-address <deployer> --nonce <n>` with
///        `n = cast nonce <deployer> --rpc-url $REACTIVE_RPC_URL`, or
///      - `LASNA_NONCE=<n>` (and optionally `LASNA_DEPLOYER`, default the broadcasting account), which this script
///        turns into `vm.computeCreateAddress(LASNA_DEPLOYER, LASNA_NONCE)`.
///      The RSC deploy must then be the deployer's next Lasna transaction (DeployReactive sends it first).
///      Or pass neither and later call `setRvmId(<rsc>)` once (owner only); callbacks revert until then.
///
///      Env:
///      - `HOOK`: DarwinHook on 1301
///      - `CURRENCY0`, `CURRENCY1`, `POOL_FEE` (uint24), `TICK_SPACING` (int24): the Darwin pool key (hooks = HOOK)
///      - `CALLBACK_PROXY` (default `0x775c9B990ADe401060B78D0e98684eEf8d2466C1`)
///      - `RSC_ID` or `LASNA_NONCE` [+ `LASNA_DEPLOYER`] (optional, see above)
///      - `PROXY_DEPOSIT` (wei, default 0.01 ether): credited via `proxy.depositTo{value}(receiver)`
///
///      Usage:
///      forge script script/DeployReceiver.s.sol:DeployReceiverScript --rpc-url $UNICHAIN_SEPOLIA_RPC_URL \
///        --account darwin-deployer --sender <deployer> --broadcast
contract DeployReceiverScript is Script {
    address internal constant UNICHAIN_SEPOLIA_CALLBACK_PROXY = 0x775c9B990ADe401060B78D0e98684eEf8d2466C1;

    function run() external returns (DarwinCallbackReceiver receiver) {
        address proxy = vm.envOr("CALLBACK_PROXY", UNICHAIN_SEPOLIA_CALLBACK_PROXY);
        address hook = vm.envAddress("HOOK");
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(vm.envAddress("CURRENCY0")),
            currency1: Currency.wrap(vm.envAddress("CURRENCY1")),
            fee: uint24(vm.envUint("POOL_FEE")),
            tickSpacing: int24(vm.envInt("TICK_SPACING")),
            hooks: IHooks(hook)
        });
        address rscId = _rscId();
        uint256 deposit = vm.envOr("PROXY_DEPOSIT", uint256(0.01 ether));

        vm.startBroadcast();
        receiver = new DarwinCallbackReceiver(proxy, hook, key, rscId);
        if (deposit > 0) IReactiveReserves(proxy).depositTo{value: deposit}(address(receiver));
        vm.stopBroadcast();

        console2.log("DarwinCallbackReceiver", address(receiver));
        console2.log("poolId");
        console2.logBytes32(receiver.poolId());
        console2.log("rvm id (RSC)", rscId);
        console2.log("proxy deposit", deposit);
    }

    function _rscId() internal view returns (address) {
        address id = vm.envOr("RSC_ID", address(0));
        if (id != address(0)) return id;
        uint256 nonce = vm.envOr("LASNA_NONCE", type(uint256).max);
        if (nonce == type(uint256).max) return address(0);
        address deployer = vm.envOr("LASNA_DEPLOYER", msg.sender);
        return vm.computeCreateAddress(deployer, nonce);
    }
}
