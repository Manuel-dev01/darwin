// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {DarwinHook} from "../src/DarwinHook.sol";
import {DarwinExtension} from "../src/DarwinExtension.sol";

/// @notice Deploys DarwinExtension, then mines a CREATE2 salt for the 0x38C0 flags and deploys DarwinHook pointing at it.
/// @dev Usage: POOL_MANAGER=<addr> forge script script/DeployDarwinHook.s.sol --rpc-url $RPC --account darwin-deployer --broadcast
contract DeployDarwinHookScript is Script {
    function run() external returns (DarwinHook hook) {
        IPoolManager pm = IPoolManager(vm.envAddress("POOL_MANAGER"));
        address owner = vm.envOr("DARWIN_OWNER", msg.sender);
        uint160 flags = uint160(
            Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
                | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
        );
        vm.startBroadcast();
        DarwinExtension ext = new DarwinExtension(pm);
        vm.stopBroadcast();

        bytes memory args = abi.encode(pm, owner, address(ext));
        (address expected, bytes32 salt) = HookMiner.find(CREATE2_FACTORY, flags, type(DarwinHook).creationCode, args);

        vm.startBroadcast();
        hook = new DarwinHook{salt: salt}(pm, owner, address(ext));
        vm.stopBroadcast();

        require(address(hook) == expected, "DeployDarwinHook: address mismatch");
        console2.log("DarwinExtension", address(ext));
        console2.log("DarwinHook", address(hook));
    }
}
