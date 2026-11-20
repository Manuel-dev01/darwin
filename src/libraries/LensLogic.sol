// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolConfig, PoolState, Sleeve} from "../types/DarwinTypes.sol";

/// @title LensLogic
/// @notice External (linked) library that ABI-encodes the hook's structs, so the large struct encoders live outside
///         DarwinHook. `DarwinLens` decodes them into typed getters.
library LensLogic {
    uint8 internal constant POOL_STATE = 0;
    uint8 internal constant POOL_CONFIG = 1;
    uint8 internal constant SLEEVE = 2;

    function encodeState(PoolState storage ps) public view returns (bytes memory) {
        return abi.encode(ps);
    }

    function encodeConfig(PoolConfig storage cfg) public view returns (bytes memory) {
        return abi.encode(cfg);
    }

    function encodeSleeve(Sleeve storage s) public view returns (bytes memory) {
        return abi.encode(s);
    }
}
