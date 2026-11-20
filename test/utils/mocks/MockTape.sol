// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IDarwinTape} from "../../../src/interfaces/IDarwinTape.sol";

/// @notice IDarwinTape with settable per-window TWAP and sigma, plus misbehaviour modes for strategy isolation tests.
contract MockTape is IDarwinTape {
    enum Mode {
        Normal,
        Revert,
        GasBomb,
        ShortReturn,
        ReturnBomb,
        BadInt24
    }

    /// @notice Mode applied to every call (overrides per-window modes unless Normal).
    Mode public mode;
    /// @notice Per-window mode, used when the global mode is Normal.
    mapping(uint32 window => Mode) public windowMode;
    mapping(uint32 window => int24) internal _twap;
    mapping(uint32 window => uint256) internal _sigma;

    function setMode(Mode m) external {
        mode = m;
    }

    function setWindowMode(uint32 window, Mode m) external {
        windowMode[window] = m;
    }

    function setTwap(uint32 window, int24 tick) external {
        _twap[window] = tick;
    }

    function setSigma(uint32 window, uint256 sigma) external {
        _sigma[window] = sigma;
    }

    function twapTick(PoolId, uint32 window) external view returns (int24) {
        _misbehave(window);
        return _twap[window];
    }

    function sigmaTicks(PoolId, uint32 window) external view returns (uint256) {
        _misbehave(window);
        return _sigma[window];
    }

    function _misbehave(uint32 window) internal view {
        Mode m = mode;
        if (m == Mode.Normal) m = windowMode[window];
        if (m == Mode.Normal) return;
        if (m == Mode.Revert) revert("tape down");
        if (m == Mode.GasBomb) {
            uint256 x;
            while (true) {
                x++;
            }
        }
        if (m == Mode.ShortReturn) {
            assembly {
                mstore(0, 7)
                return(0, 16)
            }
        }
        if (m == Mode.ReturnBomb) {
            assembly {
                return(0, 50000)
            }
        }
        if (m == Mode.BadInt24) {
            assembly {
                mstore(0, 0x40000000) // 2^30: not a valid int24, and a huge sigma
                return(0, 32)
            }
        }
    }
}
