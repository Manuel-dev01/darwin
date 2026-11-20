// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IDarwinStrategy} from "../interfaces/IDarwinStrategy.sol";
import {StrategyLib} from "./StrategyLib.sol";

/// @title PassiveFullRange
/// @notice The passive benchmark every Darwin pool carries: always the full usable range, never a limit range.
/// @dev Stateless and oracle-agnostic. It is the yardstick active curators must beat on the same tape.
contract PassiveFullRange is IDarwinStrategy {
    /// @inheritdoc IDarwinStrategy
    function proposeRanges(bytes32, int24, int24, int24 tickSpacing) external pure returns (RangeProposal memory) {
        return StrategyLib.fullRange(tickSpacing);
    }
}
