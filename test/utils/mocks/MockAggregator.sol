// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {AggregatorV3Interface} from "../../../src/interfaces/AggregatorV3Interface.sol";

/// @notice Settable Chainlink-style aggregator for tests. Every round field can be set independently.
contract MockAggregator is AggregatorV3Interface {
    uint8 public decimals;
    uint80 public roundId;
    int256 public answer;
    uint256 public startedAt;
    uint256 public updatedAt;
    uint80 public answeredInRound;
    bool public reverts;

    constructor(uint8 decimals_) {
        decimals = decimals_;
    }

    /// @notice Starts a new, consistent round at the current block time.
    function setAnswer(int256 answer_) external {
        roundId++;
        answer = answer_;
        startedAt = block.timestamp;
        updatedAt = block.timestamp;
        answeredInRound = roundId;
    }

    /// @notice Overwrites every round field.
    function setRound(uint80 roundId_, int256 answer_, uint256 startedAt_, uint256 updatedAt_, uint80 answeredInRound_)
        external
    {
        roundId = roundId_;
        answer = answer_;
        startedAt = startedAt_;
        updatedAt = updatedAt_;
        answeredInRound = answeredInRound_;
    }

    function setDecimals(uint8 decimals_) external {
        decimals = decimals_;
    }

    function setStartedAt(uint256 startedAt_) external {
        startedAt = startedAt_;
    }

    function setUpdatedAt(uint256 updatedAt_) external {
        updatedAt = updatedAt_;
    }

    function setAnsweredInRound(uint80 answeredInRound_) external {
        answeredInRound = answeredInRound_;
    }

    function setReverts(bool reverts_) external {
        reverts = reverts_;
    }

    function description() external pure returns (string memory) {
        return "MOCK / USD";
    }

    function version() external pure returns (uint256) {
        return 4;
    }

    function getRoundData(uint80) external view returns (uint80, int256, uint256, uint256, uint80) {
        return _round();
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return _round();
    }

    function _round() internal view returns (uint80, int256, uint256, uint256, uint80) {
        require(!reverts, "MockAggregator: reverts");
        return (roundId, answer, startedAt, updatedAt, answeredInRound);
    }
}
