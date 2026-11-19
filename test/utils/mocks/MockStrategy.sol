// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IDarwinStrategy} from "../../../src/interfaces/IDarwinStrategy.sol";

/// @notice Strategy with settable output and misbehaviour modes, for guardrail and isolation tests.
contract MockStrategy is IDarwinStrategy {
    enum Mode {
        Normal,
        Revert,
        Loop,
        ReturnBomb,
        ShortReturn,
        BadInt24
    }

    RangeProposal internal r;
    Mode public mode;

    function set(int24 bl, int24 bu, int24 ll, int24 lu) external {
        r = RangeProposal(bl, bu, ll, lu);
    }

    function setMode(Mode m) external {
        mode = m;
    }

    function proposeRanges(bytes32, int24, int24, int24) external view returns (RangeProposal memory) {
        Mode m = mode;
        if (m == Mode.Revert) revert("nope");
        if (m == Mode.Loop) {
            uint256 x;
            while (true) {
                x++;
            }
        }
        if (m == Mode.ReturnBomb) {
            assembly {
                return(0, 20000)
            }
        }
        if (m == Mode.ShortReturn) {
            assembly {
                mstore(0, 0)
                mstore(32, 0)
                return(0, 64)
            }
        }
        if (m == Mode.BadInt24) {
            assembly {
                mstore(0, 0x40000000) // 2^30, not a valid int24
                mstore(32, 0)
                mstore(64, 0)
                mstore(96, 0)
                return(0, 128)
            }
        }
        return r;
    }
}
