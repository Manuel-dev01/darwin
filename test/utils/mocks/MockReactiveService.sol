// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Stand-in for the Reactive subscription service (`0x…fffFfF`). Etching code there makes reactive-lib's
///         `detectVm` report a Reactive Network instance (`vm == false`), so constructors subscribe.
contract MockReactiveService {
    struct Subscription {
        address subscriber;
        uint256 chainId;
        address target;
        uint256 topic0;
        uint256 topic1;
        uint256 topic2;
        uint256 topic3;
    }

    Subscription[] internal _subs;

    function subscribe(uint256 chainId, address target, uint256 topic0, uint256 topic1, uint256 topic2, uint256 topic3)
        external
    {
        _subs.push(Subscription(msg.sender, chainId, target, topic0, topic1, topic2, topic3));
    }

    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external {}

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    function subscriptionCount() external view returns (uint256) {
        return _subs.length;
    }

    function subscription(uint256 i) external view returns (Subscription memory) {
        return _subs[i];
    }

    receive() external payable {}
}
