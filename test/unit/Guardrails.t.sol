// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Guardrails} from "../../src/libraries/Guardrails.sol";
import {IDarwinStrategy} from "../../src/interfaces/IDarwinStrategy.sol";

contract GuardrailsHarness {
    function check(int24 bl, int24 bu, int24 ll, int24 lu, int24 oracleTick, Guardrails.Params memory p)
        external
        pure
        returns (bool)
    {
        return Guardrails.checkProposal(IDarwinStrategy.RangeProposal(bl, bu, ll, lu), oracleTick, p);
    }

    function value(uint256 b, uint256 a, uint16 bps) external pure {
        Guardrails.checkValueConserved(b, a, bps);
    }
}

contract GuardrailsTest is Test {
    GuardrailsHarness h = new GuardrailsHarness();
    Guardrails.Params p = Guardrails.Params({tickSpacing: 60, minWidth: 120, maxWidth: 20_000, maxOffset: 1200});

    function test_validBaseOnly() public view {
        assertFalse(h.check(-600, 600, 0, 0, 30, p));
    }

    function test_validBaseAndLimitAbove() public view {
        assertTrue(h.check(-600, 600, 60, 660, 30, p));
    }

    function test_validBaseAndLimitBelow() public view {
        assertTrue(h.check(-600, 600, -660, -60, -30, p));
    }

    function test_oracleOnUpperEdgeIsOutside() public {
        vm.expectRevert(Guardrails.BaseMustContainOracle.selector);
        h.check(-600, 600, 0, 0, 600, p);
    }

    function test_oracleOnLowerEdgeIsInside() public view {
        h.check(-600, 600, 0, 0, -600, p);
    }

    function test_limitTouchingOracleTickFromBelowIsOneSided() public view {
        // limit [.., oracleTick]: upper == oracleTick counts as below
        h.check(-600, 600, -660, 0, 0, p);
    }

    function test_limitContainingOracleRejected() public {
        vm.expectRevert(Guardrails.LimitMustBeOneSided.selector);
        h.check(-600, 600, -60, 60, 0, p);
    }

    function test_fullRangeExemptFromWidthAndOffset() public view {
        h.check(TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 0, 0, 50_000, p);
    }

    function test_widthBounds() public {
        vm.expectRevert(Guardrails.WidthOutOfBounds.selector);
        h.check(-60, 0, 0, 0, -30, p);
        vm.expectRevert(Guardrails.WidthOutOfBounds.selector);
        h.check(-10_020, 10_020, 0, 0, 0, p);
        h.check(-60, 60, 0, 0, 0, p); // exactly minWidth
        h.check(-10_020, 9_960, 0, 0, 0, p); // 19,980 <= maxWidth
    }

    function test_valueConservation() public {
        h.value(10_000, 9_950, 50); // exactly at the bound
        vm.expectRevert();
        h.value(10_000, 9_949, 50);
        h.value(10_000, 20_000, 0); // gains are fine
    }

    function testFuzz_acceptedProposalsSatisfyRules(int24 bl, int24 w, int24 oracleTick) public view {
        bl = int24(bound(bl, -10_000, 10_000)) / 60 * 60;
        w = int24(bound(w, 2, 333)) * 60;
        int24 bu = bl + w;
        oracleTick = int24(bound(oracleTick, -20_000, 20_000));
        try h.check(bl, bu, 0, 0, oracleTick, p) {
            assertTrue(oracleTick >= bl && oracleTick < bu);
            assertEq(bl % 60, 0);
            assertLe(w, p.maxWidth);
            int256 mid = (int256(bl) + int256(bu)) / 2;
            assertLe(mid > oracleTick ? mid - oracleTick : oracleTick - mid, int256(p.maxOffset));
        } catch {}
    }
}
