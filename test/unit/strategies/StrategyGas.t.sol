// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {IDarwinStrategy} from "../../../src/interfaces/IDarwinStrategy.sol";
import {PassiveFullRange} from "../../../src/strategies/PassiveFullRange.sol";
import {VolBand} from "../../../src/strategies/VolBand.sol";
import {MomentumSkew} from "../../../src/strategies/MomentumSkew.sol";
import {MeanRevert} from "../../../src/strategies/MeanRevert.sol";
import {SignedRangeStrategy} from "../../../src/strategies/SignedRangeStrategy.sol";
import {MockTape} from "../../utils/mocks/MockTape.sol";
import {StrategyTestBase} from "./StrategyTestBase.t.sol";

/// @notice Cold-access gas of every strategy's proposeRanges, measured through the hook-identical capped staticcall.
contract StrategyGasTest is StrategyTestBase {
    uint256 internal constant TARGET = 40_000;

    function _cold(IDarwinStrategy s, address tape, int24 poolTick) internal returns (uint256 g) {
        vm.cool(address(s));
        if (tape != address(0)) vm.cool(tape);
        (, g) = _call(s, POOL, 30, poolTick, 60);
    }

    function test_coldGasUnderTarget() public {
        MockTape tape = new MockTape();
        tape.setSigma(3600, 1000);
        tape.setTwap(300, 100);
        SignedRangeStrategy signed = new SignedRangeStrategy(vm.addr(0xA11CE), 600);

        uint256[5] memory g = [
            _cold(new PassiveFullRange(), address(0), 30),
            _cold(new VolBand(tape, 3600, 300, 120, 20_000), address(tape), 30),
            _cold(new MomentumSkew(tape, 300, 3600, 2400, 600, 600, 50), address(tape), 30),
            _cold(new MeanRevert(2400, 300, 400, 1200), address(0), 1000),
            _cold(signed, address(0), 30)
        ];
        console2.log("cold gas PassiveFullRange:", g[0]);
        console2.log("cold gas VolBand (mock tape):", g[1]);
        console2.log("cold gas MomentumSkew (mock tape, uptrend):", g[2]);
        console2.log("cold gas MeanRevert (limit placed):", g[3]);
        console2.log("cold gas SignedRangeStrategy (fallback):", g[4]);
        for (uint256 i; i < 5; ++i) {
            assertLt(g[i], TARGET);
        }
    }
}
