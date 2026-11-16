// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {IReactive} from "reactive-lib/interfaces/IReactive.sol";
import {AbstractCallback} from "reactive-lib/abstract-base/AbstractCallback.sol";
import {ERC6909} from "@uniswap/v4-core/src/ERC6909.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {AggregatorV3Interface} from "../../src/interfaces/AggregatorV3Interface.sol";

/// @notice Proves every pinned dependency resolves and the flag constants Darwin relies on hold.
contract ToolchainTest is Test {
    function test_soladyExpWadAndSqrt() public pure {
        assertEq(FixedPointMathLib.expWad(0), 1e18);
        assertEq(FixedPointMathLib.sqrt(1e36), 1e18);
        assertEq(SafeCastLib.toUint128(uint256(type(uint128).max)), type(uint128).max);
    }

    function test_darwinFlagsAre0x38C0() public pure {
        uint160 flags = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG;
        assertEq(uint256(flags), 0x38C0);
    }

    function test_reactiveCallbackEventSelector() public pure {
        assertEq(IReactive.Callback.selector, keccak256("Callback(uint256,address,uint64,bytes)"));
        // Silence unused-import warnings while still forcing compilation of these units.
        AbstractCallback cb;
        ERC6909 shares;
        AggregatorV3Interface feed;
        (cb, shares, feed);
    }
}
