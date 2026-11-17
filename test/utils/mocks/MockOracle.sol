// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IOracleAdapter} from "../../../src/interfaces/IOracleAdapter.sol";

/// @notice Settable oracle for tests.
contract MockOracle is IOracleAdapter {
    uint160 public price;
    bool public fresh = true;

    constructor(uint160 sqrtPriceX96_) {
        price = sqrtPriceX96_;
    }

    function set(uint160 sqrtPriceX96_) external {
        price = sqrtPriceX96_;
    }

    function setFresh(bool f) external {
        fresh = f;
    }

    function sqrtPriceX96() external view returns (uint160) {
        if (!fresh) revert StaleOracle();
        return price;
    }

    function isFresh() external view returns (bool) {
        return fresh;
    }
}
