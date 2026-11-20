// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Guardrails} from "../../../src/libraries/Guardrails.sol";
import {IDarwinStrategy} from "../../../src/interfaces/IDarwinStrategy.sol";

/// @notice Exposes the hook's guardrail check as an external call so tests can try/catch it.
contract StrategyGuardrailsHarness {
    function check(IDarwinStrategy.RangeProposal memory r, int24 oracleTick, Guardrails.Params memory p)
        external
        pure
        returns (bool)
    {
        return Guardrails.checkProposal(r, oracleTick, p);
    }
}

/// @notice Shared helpers: hook-identical gas-capped call, guardrail params per tick spacing, fuzz input shaping.
/// @dev Guardrail params used for every strategy fuzz: minWidth = 2 * tickSpacing (120 at spacing 60),
///      maxWidth = 20_000 and maxOffset = 1_200 at every spacing. 20_000 is a multiple of 2 * 200, so spacing 200
///      needs no larger maxWidth, and 1_200 is six spacings at 200, so maxOffset needs no scaling either.
abstract contract StrategyTestBase is Test {
    uint256 internal constant HOOK_GAS = 100_000;
    uint256 internal constant GAS_BUDGET = 60_000;
    bytes32 internal constant POOL = bytes32(uint256(1));

    StrategyGuardrailsHarness internal gh = new StrategyGuardrailsHarness();

    function _ts(uint256 i) internal pure returns (int24) {
        i = i % 4;
        if (i == 0) return 1;
        if (i == 1) return 10;
        if (i == 2) return 60;
        return 200;
    }

    function _params(int24 ts) internal pure returns (Guardrails.Params memory) {
        return Guardrails.Params({tickSpacing: ts, minWidth: 2 * ts, maxWidth: 20_000, maxOffset: 1200});
    }

    function _oracle(int256 raw) internal pure returns (int24) {
        return int24(bound(raw, -800_000, 800_000));
    }

    /// @dev Any oracle tick some proposal can serve: [minUsableTick, maxUsableTick).
    function _oracleAnywhere(int256 raw, int24 ts) internal pure returns (int24) {
        return int24(bound(raw, TickMath.minUsableTick(ts), int256(TickMath.maxUsableTick(ts)) - 1));
    }

    function _poolNear(int24 oracleTick, int256 raw) internal pure returns (int24) {
        return int24(bound(int256(oracleTick) + bound(raw, -5_000, 5_000), TickMath.MIN_TICK, TickMath.MAX_TICK));
    }

    /// @dev Exactly how the hook calls a strategy: a staticcall capped at 100k gas that must return 128 bytes.
    function _call(IDarwinStrategy s, bytes32 poolId, int24 oracleTick, int24 poolTick, int24 ts)
        internal
        view
        returns (IDarwinStrategy.RangeProposal memory r, uint256 gasUsed)
    {
        bytes memory cd = abi.encodeCall(IDarwinStrategy.proposeRanges, (poolId, oracleTick, poolTick, ts));
        uint256 g = gasleft();
        (bool ok, bytes memory ret) = address(s).staticcall{gas: HOOK_GAS}(cd);
        gasUsed = g - gasleft();
        require(ok, "strategy call failed");
        require(ret.length == 128, "return length != 128");
        r = abi.decode(ret, (IDarwinStrategy.RangeProposal));
    }

    /// @dev Calls like the hook, then asserts the gas budget and every guardrail.
    function _assertProposalOk(IDarwinStrategy s, bytes32 poolId, int24 oracleTick, int24 poolTick, int24 ts)
        internal
        returns (IDarwinStrategy.RangeProposal memory r, bool hasLimit)
    {
        uint256 gasUsed;
        (r, gasUsed) = _call(s, poolId, oracleTick, poolTick, ts);
        assertLt(gasUsed, GAS_BUDGET, "gas budget");
        try gh.check(r, oracleTick, _params(ts)) returns (bool l) {
            hasLimit = l;
        } catch (bytes memory err) {
            emit log_named_int("oracleTick", oracleTick);
            emit log_named_int("tickSpacing", ts);
            emit log_named_int("baseLower", r.baseLower);
            emit log_named_int("baseUpper", r.baseUpper);
            emit log_named_int("limitLower", r.limitLower);
            emit log_named_int("limitUpper", r.limitUpper);
            emit log_named_bytes("guardrail error", err);
            fail();
        }
    }

    function _isFull(IDarwinStrategy.RangeProposal memory r, int24 ts) internal pure returns (bool) {
        return r.baseLower == TickMath.minUsableTick(ts) && r.baseUpper == TickMath.maxUsableTick(ts);
    }
}
