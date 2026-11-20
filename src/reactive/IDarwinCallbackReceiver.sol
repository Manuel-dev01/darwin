// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IDarwinCallbackReceiver
/// @notice Callbacks the Darwin reactive contract requests on Unichain Sepolia.
/// @dev In every callback the first argument is the RVM id: the reactive contract passes `address(0)` and the
///      Reactive Network overwrites it with the reactive contract's own address. `poolId` is the Darwin pool's id
///      (`PoolId.unwrap(key.toId())`); the receiver keeps the full `PoolKey`.
interface IDarwinCallbackReceiver {
    /// @notice The hook emitted `EpochDue`: settle the epoch, then run one reallocation batch.
    function onEpochDue(address rvm, bytes32 poolId) external;

    /// @notice The hook emitted `ReallocationStep(done = false)`: run the next reallocation batch.
    function onReallocate(address rvm, bytes32 poolId) external;

    /// @notice The hook emitted `SleeveOutOfRange` for `sleeveId`: re-place that sleeve.
    function onOutOfRange(address rvm, bytes32 poolId, uint8 sleeveId) external;

    /// @notice The Chainlink reference price moved past the threshold: re-place every live sleeve.
    function onOracleMove(address rvm, bytes32 poolId) external;
}
