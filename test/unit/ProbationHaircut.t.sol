// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {ProbationLogic} from "../../src/libraries/ProbationLogic.sol";

/// @notice The promotion haircut: 20% off the probe's reward sum, always toward minus infinity, before it is compared
///         with the passive expert's sum over the same epochs.
contract ProbationHaircutTest is Test {
    function test_gainsAreCutBy20Percent() public pure {
        assertTrue(ProbationLogic.passes(100, 79)); // 80 > 79
        assertFalse(ProbationLogic.passes(100, 80)); // 80 is not > 80
    }

    function test_lossesAreDeepenedBy20Percent() public pure {
        assertTrue(ProbationLogic.passes(-100, -121)); // -120 > -121
        assertFalse(ProbationLogic.passes(-100, -120));
        assertFalse(ProbationLogic.passes(-100, -100)); // a plain x0.8 would wrongly pass this (-80 > -100)
    }

    function test_tieAtZeroFails() public pure {
        assertFalse(ProbationLogic.passes(0, 0));
    }

    /// The haircut never helps: passing implies beating passive outright, and never passes when it doesn't.
    function testFuzz_haircutIsConservative(int96 v, int96 p) public pure {
        if (ProbationLogic.passes(v, p)) assertGt(int256(v), int256(p));
    }
}
