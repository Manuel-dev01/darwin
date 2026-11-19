// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

import {Sleeve, PositionRef} from "../types/DarwinTypes.sol";
import {IDarwinStrategy} from "../interfaces/IDarwinStrategy.sol";
import {Guardrails} from "./Guardrails.sol";
import {PriceMath} from "./PriceMath.sol";
import {MarkToOracle} from "./MarkToOracle.sol";

/// @title SleeveLogic
/// @notice External (linked) library holding the liquidity mechanics of a sleeve. Its functions run by DELEGATECALL in
///         the hook's context, so the hook remains the only position owner and `noSelfCall` still applies; the code
///         lives outside the hook to keep DarwinHook under the 24,576-byte limit.
library SleeveLogic {
    using SafeCastLib for uint256;

    uint256 internal constant STRATEGY_GAS = 100_000;

    error StrategyFailed();

    /// @notice Remove all of a sleeve's liquidity into its idle claims, collecting every accrued fee.
    function removeAll(IPoolManager pm, PoolKey memory key, Sleeve storage s, bytes32 salt) public {
        uint256 idle0 = s.idle0;
        uint256 idle1 = s.idle1;
        for (uint256 j; j < s.nPos; ++j) {
            PositionRef storage p = s.pos[j];
            if (p.liquidity == 0) continue;
            (BalanceDelta d,) = pm.modifyLiquidity(
                key,
                ModifyLiquidityParams({
                    tickLower: p.tickLower,
                    tickUpper: p.tickUpper,
                    liquidityDelta: -int256(uint256(p.liquidity)),
                    salt: salt
                }),
                ""
            );
            idle0 += uint256(int256(d.amount0()));
            idle1 += uint256(int256(d.amount1()));
            p.liquidity = 0;
        }
        s.nPos = 0;
        s.idle0 = idle0.toUint128();
        s.idle1 = idle1.toUint128();
    }

    /// @notice Rebalance body (inside unlock): remove everything, place base + limit from idle at the pool price, and
    ///         check value conservation at the oracle price. Settlement is left to the caller.
    function rebalance(
        IPoolManager pm,
        PoolKey memory key,
        Sleeve storage s,
        bytes32 salt,
        IDarwinStrategy.RangeProposal memory r,
        uint160 sqrtPool,
        uint160 sqrtOracle,
        uint16 maxValueLossBps
    ) public {
        removeAll(pm, key, s, salt);
        uint256 before = PriceMath.value(s.idle0, s.idle1, sqrtOracle);

        uint8 n;
        if (_place(pm, key, s, salt, sqrtPool, r.baseLower, r.baseUpper, 0) > 0) n = 1;
        if (r.limitLower != r.limitUpper) {
            if (_place(pm, key, s, salt, sqrtPool, r.limitLower, r.limitUpper, n) > 0) n++;
        }
        s.nPos = n;

        (uint256 p0, uint256 p1) = MarkToOracle.positionsAt(sqrtOracle, s.pos, n);
        Guardrails.checkValueConserved(before, PriceMath.value(p0 + s.idle0, p1 + s.idle1, sqrtOracle), maxValueLossBps);
    }

    /// @notice Gas-capped staticcall with a bounded return copy (no return-bomb); then every guardrail.
    function proposeChecked(
        IDarwinStrategy strategy,
        bytes32 poolId,
        int24 oracleTick,
        int24 poolTick,
        Guardrails.Params memory g
    ) public view returns (IDarwinStrategy.RangeProposal memory r) {
        bytes memory cd = abi.encodeCall(IDarwinStrategy.proposeRanges, (poolId, oracleTick, poolTick, g.tickSpacing));
        bool ok;
        uint256 len;
        bytes memory ret = new bytes(128);
        assembly ("memory-safe") {
            ok := staticcall(STRATEGY_GAS, strategy, add(cd, 0x20), mload(cd), 0, 0)
            len := returndatasize()
            if and(ok, eq(len, 128)) { returndatacopy(add(ret, 0x20), 0, 128) }
        }
        if (!ok || len != 128) revert StrategyFailed();
        r = abi.decode(ret, (IDarwinStrategy.RangeProposal)); // validates int24 words
        Guardrails.checkProposal(r, oracleTick, g);
    }

    function _place(
        IPoolManager pm,
        PoolKey memory key,
        Sleeve storage s,
        bytes32 salt,
        uint160 sqrtPool,
        int24 lower,
        int24 upper,
        uint8 slot
    ) private returns (uint128 liquidity) {
        liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPool, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), s.idle0, s.idle1
        );
        if (liquidity == 0) return 0;
        (BalanceDelta d,) = pm.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: lower, tickUpper: upper, liquidityDelta: int256(uint256(liquidity)), salt: salt
            }),
            ""
        );
        // adds owe tokens (amounts <= 0); liquidity was derived from idle rounding down, so this never underflows
        s.idle0 -= uint128(uint256(-int256(d.amount0())));
        s.idle1 -= uint128(uint256(-int256(d.amount1())));
        s.pos[slot] = PositionRef({tickLower: lower, tickUpper: upper, liquidity: liquidity});
    }
}
