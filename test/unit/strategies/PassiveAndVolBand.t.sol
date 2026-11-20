// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IDarwinStrategy} from "../../../src/interfaces/IDarwinStrategy.sol";
import {IDarwinTape} from "../../../src/interfaces/IDarwinTape.sol";
import {PassiveFullRange} from "../../../src/strategies/PassiveFullRange.sol";
import {VolBand} from "../../../src/strategies/VolBand.sol";
import {MockTape} from "../../utils/mocks/MockTape.sol";
import {StrategyTestBase} from "./StrategyTestBase.t.sol";

contract PassiveFullRangeTest is StrategyTestBase {
    PassiveFullRange internal s = new PassiveFullRange();

    function test_alwaysFullRangeNoLimit() public view {
        for (uint256 i; i < 4; ++i) {
            int24 ts = _ts(i);
            (IDarwinStrategy.RangeProposal memory r, uint256 g) = _call(s, POOL, -12_345, 777, ts);
            assertEq(r.baseLower, TickMath.minUsableTick(ts));
            assertEq(r.baseUpper, TickMath.maxUsableTick(ts));
            assertEq(r.limitLower, r.limitUpper);
            if (ts == 60) console2.log("PassiveFullRange gas:", g);
        }
    }

    function testFuzz_passesGuardrails(int256 oracleRaw, int256 poolRaw, uint256 tsI) public {
        int24 ts = _ts(tsI);
        int24 o = _oracle(oracleRaw);
        (, bool hasLimit) = _assertProposalOk(s, POOL, o, _poolNear(o, poolRaw), ts);
        assertFalse(hasLimit);
    }

    function testFuzz_anyServableTick(int256 oracleRaw, uint256 tsI) public {
        int24 ts = _ts(tsI);
        int24 o = _oracleAnywhere(oracleRaw, ts);
        _assertProposalOk(s, POOL, o, o, ts);
    }
}

contract VolBandTest is StrategyTestBase {
    uint32 internal constant W = 3600;
    MockTape internal tape = new MockTape();
    VolBand internal s = new VolBand(tape, W, 300, 120, 20_000);

    function _width(IDarwinStrategy.RangeProposal memory r) internal pure returns (int256) {
        return int256(r.baseUpper) - r.baseLower;
    }

    function test_constructorValidates() public {
        vm.expectRevert(VolBand.ZeroTape.selector);
        new VolBand(IDarwinTape(address(0)), W, 300, 120, 20_000);
        vm.expectRevert(VolBand.ZeroWindow.selector);
        new VolBand(tape, 0, 300, 120, 20_000);
        vm.expectRevert(VolBand.ZeroK.selector);
        new VolBand(tape, W, 0, 120, 20_000);
        vm.expectRevert(VolBand.BadWidths.selector);
        new VolBand(tape, W, 300, 0, 20_000);
        vm.expectRevert(VolBand.BadWidths.selector);
        new VolBand(tape, W, 300, 600, 599);
    }

    function test_widthScalesWithSigma() public {
        uint256[5] memory sigmas = [uint256(100), 400, 1000, 5000, 10_000];
        int256[5] memory expected = [int256(240), 1200, 3000, 15_000, 19_920]; // floor to 2*60, clamp to 20_000
        int256 prev;
        for (uint256 i; i < 5; ++i) {
            tape.setSigma(W, sigmas[i]);
            (IDarwinStrategy.RangeProposal memory r, uint256 g) = _call(s, POOL, 30, 30, 60);
            assertEq(_width(r), expected[i]);
            assertGe(_width(r), prev);
            assertEq((int256(r.baseLower) + r.baseUpper) / 2, 0, "centred on the floored oracle tick");
            assertEq(r.limitLower, r.limitUpper, "no limit");
            prev = _width(r);
            if (i == 2) console2.log("VolBand gas:", g);
        }
    }

    function test_negativeOracleFloorsTowardMinusInfinity() public {
        tape.setSigma(W, 400); // width 1200
        (IDarwinStrategy.RangeProposal memory r,) = _call(s, POOL, -61, -61, 60);
        assertEq(r.baseLower, -720);
        assertEq(r.baseUpper, 480);
        (r,) = _call(s, POOL, -60, -60, 60);
        assertEq(r.baseLower, -660);
        assertEq(r.baseUpper, 540);
    }

    function test_sigmaZeroFallsBackToMaxWidth() public view {
        (IDarwinStrategy.RangeProposal memory r,) = _call(s, POOL, 0, 0, 60);
        assertEq(_width(r), 19_920);
        assertEq(s.widthFor(0), 20_000);
    }

    function test_brokenTapeFallsBackInsideHookBudget() public {
        tape.setSigma(W, 1000);
        MockTape.Mode[5] memory modes = [
            MockTape.Mode.Revert,
            MockTape.Mode.GasBomb,
            MockTape.Mode.ShortReturn,
            MockTape.Mode.ReturnBomb,
            MockTape.Mode.BadInt24
        ];
        for (uint256 i; i < 5; ++i) {
            tape.setMode(modes[i]);
            (IDarwinStrategy.RangeProposal memory r, uint256 g) = _call(s, POOL, 30, 30, 60);
            assertEq(_width(r), 19_920, "fallback (or clamp) to maxWidth");
            assertLt(g, HOOK_GAS);
            if (modes[i] == MockTape.Mode.GasBomb) console2.log("VolBand gas, gas-bomb tape:", g);
            assertTrue(gh.check(r, 30, _params(60)) == false);
        }
    }

    function test_eoaTapeFallsBack() public {
        VolBand eoa = new VolBand(IDarwinTape(address(0xBEEF)), W, 300, 120, 20_000);
        (IDarwinStrategy.RangeProposal memory r,) = _call(eoa, POOL, 0, 0, 60);
        assertEq(_width(r), 19_920);
    }

    function testFuzz_widthForClamps(uint256 sigma) public view {
        int256 w = s.widthFor(sigma);
        assertGe(w, 120);
        assertLe(w, 20_000);
        if (sigma > 0 && sigma < 6_666) assertEq(w, sigma * 3 < 120 ? int256(120) : int256(sigma * 3));
    }

    function testFuzz_passesGuardrails(int256 oracleRaw, int256 poolRaw, uint256 tsI, uint256 sigma, uint8 modeRaw)
        public
    {
        tape.setSigma(W, sigma);
        uint8 m = modeRaw % 3; // Normal, Revert, ShortReturn (the gas bomb is covered above; it exceeds 60k by design)
        tape.setMode(m == 0 ? MockTape.Mode.Normal : m == 1 ? MockTape.Mode.Revert : MockTape.Mode.ShortReturn);
        int24 ts = _ts(tsI);
        int24 o = _oracle(oracleRaw);
        (, bool hasLimit) = _assertProposalOk(s, POOL, o, _poolNear(o, poolRaw), ts);
        assertFalse(hasLimit);
    }

    function testFuzz_anyServableTick(int256 oracleRaw, uint256 tsI, uint256 sigma) public {
        tape.setSigma(W, sigma);
        int24 ts = _ts(tsI);
        int24 o = _oracleAnywhere(oracleRaw, ts);
        _assertProposalOk(s, POOL, o, o, ts);
    }
}
