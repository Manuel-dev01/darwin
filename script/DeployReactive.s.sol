// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {DarwinReactive} from "../src/reactive/DarwinReactive.sol";
import {IReactiveSystem} from "../src/reactive/IReactiveSystem.sol";

/// @title DeployReactiveScript
/// @notice Deploys DarwinReactive on Reactive Lasna (5318007) and credits its reserves at the system contract.
/// @dev Step 2 of the Reactive runbook (after DeployReceiver.s.sol on 1301). The deploy must use the Lasna nonce the
///      receiver's RSC id was precomputed from; set `EXPECTED_RSC` to abort (in simulation, before anything is sent)
///      if the address would differ.
///
///      Value sent with a deployment does not count as reserves and an indebted RSC is inactive, so this script
///      deploys with no value and then calls `0x8888.depositTo{value: RSC_DEPOSIT}(rsc)`. Check afterwards that
///      `cast call <rsc> "systemDebt()(uint256)" --rpc-url $REACTIVE_RPC_URL` returns 0.
///
///      Env:
///      - `HOOK`, `POOL_ID` (bytes32), `RECEIVER`: DarwinHook, pool id and DarwinCallbackReceiver on 1301
///      - `CL_AGGREGATOR` (default Sepolia ETH/USD aggregator `0x719E22E3D4b690E5d96cCb40619180B5427F14AE`)
///      - `ORACLE_MOVE_BPS` (default 50), `MIN_ORACLE_INTERVAL` (s, default 600), `MIN_REBALANCE_BLOCKS` (default 30)
///      - `GAS_SETTLE`, `GAS_REALLOCATE`, `GAS_REBALANCE`, `GAS_ORACLE_MOVE` (default 0 = contract defaults
///        3,000,000 / 3,000,000 / 1,500,000 / 3,000,000)
///      - `RSC_DEPOSIT` (wei, default 0.5 ether of lREACT), `EXPECTED_RSC` (optional)
///
///      Usage:
///      forge script script/DeployReactive.s.sol:DeployReactiveScript --rpc-url $REACTIVE_RPC_URL \
///        --account darwin-deployer --sender <deployer> --broadcast
///      If local simulation trips over the Reactive system contracts, add `--skip-simulation`.
contract DeployReactiveScript is Script {
    address internal constant SYSTEM = 0x8888888888888888888888888888888888888888;
    address internal constant SEPOLIA_ETH_USD_AGGREGATOR = 0x719E22E3D4b690E5d96cCb40619180B5427F14AE;

    function run() external returns (DarwinReactive rsc) {
        address hook = vm.envAddress("HOOK");
        bytes32 poolId = vm.envBytes32("POOL_ID");
        address receiver = vm.envAddress("RECEIVER");
        address aggregator = vm.envOr("CL_AGGREGATOR", SEPOLIA_ETH_USD_AGGREGATOR);
        uint256 moveBps = vm.envOr("ORACLE_MOVE_BPS", uint256(50));
        uint32 interval = uint32(vm.envOr("MIN_ORACLE_INTERVAL", uint256(600)));
        uint64 rebBlocks = uint64(vm.envOr("MIN_REBALANCE_BLOCKS", uint256(30)));
        DarwinReactive.GasLimits memory gas = DarwinReactive.GasLimits({
            settle: uint64(vm.envOr("GAS_SETTLE", uint256(0))),
            reallocate: uint64(vm.envOr("GAS_REALLOCATE", uint256(0))),
            rebalance: uint64(vm.envOr("GAS_REBALANCE", uint256(0))),
            oracleMove: uint64(vm.envOr("GAS_ORACLE_MOVE", uint256(0)))
        });
        uint256 deposit = vm.envOr("RSC_DEPOSIT", uint256(0.5 ether));
        address expected = vm.envOr("EXPECTED_RSC", address(0));

        vm.startBroadcast();
        rsc = new DarwinReactive(hook, poolId, receiver, aggregator, moveBps, interval, rebBlocks, gas);
        require(expected == address(0) || address(rsc) == expected, "DeployReactive: RSC address mismatch");
        if (deposit > 0) IReactiveSystem(SYSTEM).depositTo{value: deposit}(address(rsc));
        vm.stopBroadcast();

        console2.log("DarwinReactive", address(rsc));
        console2.log("receiver", receiver);
        console2.log("reserves deposit", deposit);
    }
}
