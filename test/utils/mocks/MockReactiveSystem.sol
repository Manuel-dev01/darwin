// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CallbackRequest} from "../../../src/reactive/IReactiveSystem.sol";

/// @notice Stand-in for the Reactive system contract (`0x8888…8888`) or a callback proxy. Etch its runtime code at
///         the real address with `vm.etch`; it records callback requests and keeps a reserves ledger.
contract MockReactiveSystem {
    struct Recorded {
        address requester;
        uint256 chainId;
        address target;
        uint64 gasLimit;
        bytes payload;
    }

    Recorded[] internal _requests;
    mapping(address => uint256) public reserves;
    mapping(address => uint256) public debt;

    function requestCallbackV_1_0(CallbackRequest calldata req) external {
        _requests.push(Recorded(msg.sender, req.chainId, req.target, req.gasLimit, req.payload));
    }

    function depositTo(address account) external payable {
        reserves[account] += msg.value;
    }

    function setDebt(address account, uint256 amount) external {
        debt[account] = amount;
    }

    function requestCount() external view returns (uint256) {
        return _requests.length;
    }

    function request(uint256 i) external view returns (Recorded memory) {
        return _requests[i];
    }

    receive() external payable {}
}
