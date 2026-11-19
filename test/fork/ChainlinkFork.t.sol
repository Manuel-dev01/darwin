// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {ChainlinkOracleAdapter} from "../../src/oracle/ChainlinkOracleAdapter.sol";
import {AggregatorV3Interface} from "../../src/interfaces/AggregatorV3Interface.sol";

/// @notice Reads the live Chainlink ETH/USD and USDC/USD feeds on Unichain Sepolia through the adapter.
/// @dev Run: forge test --match-path "test/fork/*" --fork-url $UNICHAIN_SEPOLIA_RPC_URL. Skips without a 1301 fork.
contract ChainlinkForkTest is Test {
    AggregatorV3Interface constant ETH_USD = AggregatorV3Interface(0xd9c93081210dFc33326B2af4C2c11848095E6a9a);
    AggregatorV3Interface constant USDC_USD = AggregatorV3Interface(0x25DdD2fEd0d51fe79d292Da47dd9f10AbdB4b3EC);

    function test_liveUnichainSepoliaFeeds() public {
        if (block.chainid != 1301) vm.skip(true);
        // token0 = WETH (18), token1 = USDC (6). USDC/USD only updates on its 24 h heartbeat, so allow 26 h.
        ChainlinkOracleAdapter a = new ChainlinkOracleAdapter(
            ETH_USD, USDC_USD, 18, 6, 1 days, 26 hours, AggregatorV3Interface(address(0)), 0
        );
        assertEq(a.feed0Decimals(), 8);
        assertEq(a.feed1Decimals(), 8);
        assertTrue(a.isFresh(), "live feeds fresh");
        uint160 sp = a.sqrtPriceX96();
        int24 tick = TickMath.getTickAtSqrtPrice(sp);
        (int256 eth,, int256 usd,) = a.latestAnswers();
        console2.log("ETH/USD", eth);
        console2.log("USDC/USD", usd);
        console2.log("tick", tick);
        // ETH between 500 and 10,000 USD -> tick in (-214,000, -184,000)
        assertGt(tick, -214_000);
        assertLt(tick, -184_000);
    }
}
