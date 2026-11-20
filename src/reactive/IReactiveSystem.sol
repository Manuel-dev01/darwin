// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice A cross-chain callback request, as accepted by the Reactive system contract's `requestCallbackV_1_0`.
/// @param chainId Destination chain id (e.g. 1301 for Unichain Sepolia).
/// @param target Destination contract (the callback receiver).
/// @param gasLimit Gas for the whole delivery transaction on the destination chain, proxy overhead included.
///        The network silently drops requests below 100,000.
/// @param payload Calldata for `target`. Its first argument must be an `address` placeholder: the network replaces it
///        with the requesting reactive contract's own address before delivery.
struct CallbackRequest {
    uint256 chainId;
    address target;
    uint64 gasLimit;
    bytes payload;
}

/// @title IReactiveReserves
/// @notice Prepaid-reserve accounting shared by the Reactive system contract (Lasna `0x8888…8888`) and the callback
///         proxies on destination chains (Unichain Sepolia `0x775c9B990ADe401060B78D0e98684eEf8d2466C1`).
/// @dev Value sent to a contract with its deployment sits in that contract's balance and does not count; only
///      `depositTo` credits reserves. A contract with outstanding debt is inactive.
interface IReactiveReserves {
    /// @notice Credit `account`'s reserves with `msg.value`.
    function depositTo(address account) external payable;

    /// @notice Outstanding debt of `account`.
    function debt(address account) external view returns (uint256);

    /// @notice Prepaid reserves of `account`.
    function reserves(address account) external view returns (uint256);
}

/// @title IReactiveSystem
/// @notice The Reactive Network system contract (`0x8888…8888`) as observed on Lasna (chain 5318007).
/// @dev On the current network `react(LogRecord)` is called by this contract, and callbacks are requested by calling
///      `requestCallbackV_1_0` (selector `0x6407b0c1`); the legacy `emit Callback(...)` of reactive-lib is ignored.
interface IReactiveSystem is IReactiveReserves {
    /// @notice Queue a callback transaction on `req.chainId`, paid from the caller's reserves.
    function requestCallbackV_1_0(CallbackRequest calldata req) external;
}
