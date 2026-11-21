// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title LensLogic
/// @notice The `lensData` selector shared by `DarwinExtension` (encoder) and `DarwinLens` (decoder).
library LensLogic {
    uint8 internal constant POOL_STATE = 0;
    uint8 internal constant POOL_CONFIG = 1;
    uint8 internal constant SLEEVE = 2;
    uint8 internal constant PROBE = 3;
}
