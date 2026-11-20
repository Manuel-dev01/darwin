// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {IDarwinStrategy} from "../../../src/interfaces/IDarwinStrategy.sol";
import {IDarwinTape} from "../../../src/interfaces/IDarwinTape.sol";
import {MomentumSkew} from "../../../src/strategies/MomentumSkew.sol";
import {MeanRevert} from "../../../src/strategies/MeanRevert.sol";
import {MockTape} from "../../utils/mocks/MockTape.sol";
import {StrategyTestBase} from "./StrategyTestBase.t.sol";

contract MomentumSkewTest is StrategyTestBase {
    uint32 internal constant SHORT = 300;
    uint32 internal constant LONG = 3600;
    MockTape internal tape = new MockTape();
    // base 2400, skew 600, limit 600, trend threshold 50 ticks
    MomentumSkew internal s = new MomentumSkew(tape, SHORT, LONG, 2400, 600, 600, 50);

    function _trend(int24 fast, int24 slow) internal {
        tape.setTwap(SHORT, fast);
        tape.setTwap(LONG, slow);
    }

    function test_constructorValidates() public {
        vm.expectRevert(MomentumSkew.ZeroTape.selector);
        new MomentumSkew(IDarwinTape(address(0)), SHORT, LONG, 2400, 600, 600, 50);
        vm.expectRevert(MomentumSkew.BadWindows.selector);
        new MomentumSkew(tape, 0, LONG, 2400, 600, 600, 50);
        vm.expectRevert(MomentumSkew.BadWindows.selector);
        new MomentumSkew(tape, LONG, LONG, 2400, 600, 600, 50);
        vm.expectRevert(MomentumSkew.BadWidths.selector);
        new MomentumSkew(tape, SHORT, LONG, 2400, 1200, 600, 50); // skew must stay below half the width
        vm.expectRevert(MomentumSkew.BadWidths.selector);
        new MomentumSkew(tape, SHORT, LONG, 2400, 600, 0, 50);
        vm.expectRevert(MomentumSkew.BadThreshold.selector);
        new MomentumSkew(tape, SHORT, LONG, 2400, 600, 600, -1);
    }

    function test_uptrendSkewsUpWithLimitAbove() public {
        _trend(100, 0);
        (IDarwinStrategy.RangeProposal memory r, uint256 g) = _call(s, POOL, 30, 30, 60);
        console2.log("MomentumSkew gas (trend, 2 tape reads):", g);
        assertEq(r.baseLower, -600);
        assertEq(r.baseUpper, 1800);
        assertGt(r.baseUpper - 30, 30 - r.baseLower, "more of the base above the oracle");
        assertEq(r.limitLower, 60);
        assertEq(r.limitUpper, 660);
        assertTrue(gh.check(r, 30, _params(60)));
    }

    function test_downtrendMirrors() public {
        _trend(-100, 0);
        (IDarwinStrategy.RangeProposal memory r,) = _call(s, POOL, 30, 30, 60);
        assertEq(r.baseLower, -1800);
        assertEq(r.baseUpper, 600);
        assertEq(r.limitLower, -600);
        assertEq(r.limitUpper, 0);
        assertTrue(gh.check(r, 30, _params(60)));
    }

    function test_flatIsSymmetricNoLimit() public {
        _trend(40, 0); // inside the 50-tick threshold
        (IDarwinStrategy.RangeProposal memory r,) = _call(s, POOL, 30, 30, 60);
        assertEq(r.baseLower, -1200);
        assertEq(r.baseUpper, 1200);
        assertEq(r.limitLower, r.limitUpper);
    }

    function test_negativeOracleUptrend() public {
        _trend(-1000, -2000);
        (IDarwinStrategy.RangeProposal memory r,) = _call(s, POOL, -1, -1, 60);
        assertEq(r.baseLower, -660);
        assertEq(r.baseUpper, 1740);
        assertEq(r.limitLower, 0); // > -1
        assertEq(r.limitUpper, 600);
        assertTrue(gh.check(r, -1, _params(60)));
    }

    function test_tapeFailureIsFlatInsideHookBudget() public {
        _trend(500, 0);
        // the long-window read burns its whole stipend after the short read succeeded: worst case for gas
        tape.setWindowMode(LONG, MockTape.Mode.GasBomb);
        (IDarwinStrategy.RangeProposal memory r, uint256 g) = _call(s, POOL, 30, 30, 60);
        console2.log("MomentumSkew gas, second read gas-bombs:", g);
        assertLt(g, HOOK_GAS);
        assertEq(r.baseLower, -1200);
        assertEq(r.limitLower, r.limitUpper);

        tape.setWindowMode(LONG, MockTape.Mode.Normal);
        MockTape.Mode[4] memory modes =
            [MockTape.Mode.Revert, MockTape.Mode.GasBomb, MockTape.Mode.ShortReturn, MockTape.Mode.BadInt24];
        for (uint256 i; i < 4; ++i) {
            tape.setMode(modes[i]);
            (r, g) = _call(s, POOL, 30, 30, 60);
            assertLt(g, HOOK_GAS);
            assertEq(r.baseUpper, 1200);
            assertEq(r.limitLower, r.limitUpper);
        }
    }

    function testFuzz_passesGuardrails(int256 oracleRaw, int256 poolRaw, uint256 tsI, int24 fast, int24 slow) public {
        _trend(int24(bound(fast, -10_000, 10_000)), int24(bound(slow, -10_000, 10_000)));
        int24 ts = _ts(tsI);
        int24 o = _oracle(oracleRaw);
        _assertProposalOk(s, POOL, o, _poolNear(o, poolRaw), ts);
    }

    function testFuzz_anyServableTick(int256 oracleRaw, uint256 tsI, int24 fast, int24 slow) public {
        _trend(fast, slow);
        int24 ts = _ts(tsI);
        int24 o = _oracleAnywhere(oracleRaw, ts);
        _assertProposalOk(s, POOL, o, o, ts);
    }
}

contract MeanRevertTest is StrategyTestBase {
    // base 2400, displacement threshold 300, limit width in [400, 1200]
    MeanRevert internal s = new MeanRevert(2400, 300, 400, 1200);

    function test_constructorValidates() public {
        vm.expectRevert(MeanRevert.BadWidths.selector);
        new MeanRevert(0, 300, 400, 1200);
        vm.expectRevert(MeanRevert.BadWidths.selector);
        new MeanRevert(2400, 300, 0, 1200);
        vm.expectRevert(MeanRevert.BadWidths.selector);
        new MeanRevert(2400, 300, 400, 399);
        vm.expectRevert(MeanRevert.BadThreshold.selector);
        new MeanRevert(2400, -1, 400, 1200);
    }

    function test_withinThresholdSymmetricNoLimit() public view {
        (IDarwinStrategy.RangeProposal memory r, uint256 g) = _call(s, POOL, 0, 300, 60);
        console2.log("MeanRevert gas:", g);
        assertEq(r.baseLower, -1200);
        assertEq(r.baseUpper, 1200);
        assertEq(r.limitLower, r.limitUpper);
    }

    function test_poolAboveOracleLimitBetween() public {
        (IDarwinStrategy.RangeProposal memory r,) = _call(s, POOL, 0, 1000, 60);
        assertEq(r.baseLower, -1200);
        assertEq(r.baseUpper, 1200);
        assertEq(r.limitLower, 60);
        assertEq(r.limitUpper, 960);
        assertTrue(gh.check(r, 0, _params(60)));
    }

    function test_poolBelowOracleLimitBetween() public {
        (IDarwinStrategy.RangeProposal memory r,) = _call(s, POOL, 0, -1000, 60);
        assertEq(r.limitLower, -960); // floor(-1000) = -1020, one spacing above the pool tick
        assertEq(r.limitUpper, 0);
        assertTrue(gh.check(r, 0, _params(60)));
    }

    function test_farDisplacementCapsFarEdge() public view {
        (IDarwinStrategy.RangeProposal memory r,) = _call(s, POOL, 0, 5000, 60);
        assertEq(r.limitLower, 60, "near edge stays at the oracle");
        assertEq(r.limitUpper, 1260);
        (r,) = _call(s, POOL, -30, -5030, 60);
        assertEq(r.limitUpper, -60);
        assertEq(r.limitLower, -1260);
    }

    function test_gapNarrowerThanMinLimitDropsIt() public {
        MeanRevert eager = new MeanRevert(2400, 0, 400, 1200);
        (IDarwinStrategy.RangeProposal memory r,) = _call(eager, POOL, 0, 350, 60); // [60, 300] is only 240 wide
        assertEq(r.limitLower, r.limitUpper);
    }

    function testFuzz_passesGuardrailsAndSitsBetween(int256 oracleRaw, int256 poolRaw, uint256 tsI) public {
        int24 ts = _ts(tsI);
        int24 o = _oracle(oracleRaw);
        int24 p = _poolNear(o, poolRaw);
        (IDarwinStrategy.RangeProposal memory r, bool hasLimit) = _assertProposalOk(s, POOL, o, p, ts);
        if (hasLimit) {
            if (p > o) {
                assertGt(r.limitLower, o);
                assertLe(r.limitUpper, p, "limit sits below the pool tick");
            } else {
                assertLe(r.limitUpper, o);
                assertGt(r.limitLower, p, "limit sits above the pool tick");
            }
        }
    }

    function testFuzz_anyServableTick(int256 oracleRaw, int256 poolRaw, uint256 tsI) public {
        int24 ts = _ts(tsI);
        int24 o = _oracleAnywhere(oracleRaw, ts);
        _assertProposalOk(s, POOL, o, _poolNear(o, poolRaw), ts);
    }
}
