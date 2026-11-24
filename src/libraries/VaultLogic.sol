// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

import {Sleeve, PositionRef} from "../types/DarwinTypes.sol";
import {ShareMath} from "./ShareMath.sol";
import {MarkToOracle} from "./MarkToOracle.sol";
import {PriceMath} from "./PriceMath.sol";

/// @title VaultLogic
/// @notice External (linked) library for the per-sleeve parts of withdrawal and valuation.
///         Runs by DELEGATECALL in the hook's context.
library VaultLogic {
    using SafeCastLib for uint256;

    /// @notice In-kind withdrawal slice from every sleeve (inside unlock).
    /// @dev For each position: remove floor(L * shares / (supply + V)). The PoolManager returns principal + ALL fees;
    ///      the user gets principal + floor(fees * shares / (supply + V)) and the rest of the fees go to the sleeve's
    ///      idle claims. Idle claims are sliced the same way. Every rounding favours the vault.
    function withdrawFromSleeves(
        IPoolManager pm,
        PoolKey memory key,
        mapping(uint8 => Sleeve) storage sleeves,
        uint8 n,
        uint256 shares,
        uint256 supply
    ) public returns (uint256 out0, uint256 out1) {
        for (uint8 i; i < n; ++i) {
            (uint256 u0, uint256 u1) = _withdrawFromSleeve(pm, key, sleeves[i], bytes32(uint256(i)), shares, supply);
            out0 += u0;
            out1 += u1;
        }
    }

    function _withdrawFromSleeve(
        IPoolManager pm,
        PoolKey memory key,
        Sleeve storage s,
        bytes32 salt,
        uint256 shares,
        uint256 supply
    ) private returns (uint256 u0, uint256 u1) {
        u0 = ShareMath.portion(s.idle0, shares, supply);
        u1 = ShareMath.portion(s.idle1, shares, supply);
        uint256 idle0 = s.idle0 - u0;
        uint256 idle1 = s.idle1 - u1;
        for (uint256 j; j < s.nPos; ++j) {
            (uint256 a0, uint256 a1, uint256 k0, uint256 k1) = _removeSlice(pm, key, salt, s.pos[j], shares, supply);
            u0 += a0;
            u1 += a1;
            idle0 += k0;
            idle1 += k1;
        }
        s.idle0 = idle0.toUint128();
        s.idle1 = idle1.toUint128();
        // Scores measure the curator, not depositor flows: the epoch-start basket, its value and the reallocation
        // target shrink by the same slice. Otherwise every withdrawal would be scored as a loss.
        s.hodl0 -= uint128(ShareMath.portion(s.hodl0, shares, supply));
        s.hodl1 -= uint128(ShareMath.portion(s.hodl1, shares, supply));
        s.startValue -= uint128(ShareMath.portion(s.startValue, shares, supply));
        s.targetValue -= uint128(ShareMath.portion(s.targetValue, shares, supply));
    }

    /// @notice Token totals across sleeves at `sqrtPriceX96`: idle + position principal + uncollected fees.
    /// @dev Runs by delegatecall, so `address(this)` is the hook, the owner of every position.
    function sleevesAt(
        IPoolManager pm,
        PoolId id,
        mapping(uint8 => Sleeve) storage sleeves,
        uint8 n,
        uint160 sqrtPriceX96
    ) public view returns (uint256 a0, uint256 a1) {
        for (uint8 i; i < n; ++i) {
            (uint256 s0, uint256 s1) = MarkToOracle.sleeveAt(pm, id, address(this), i, sqrtPriceX96, sleeves[i]);
            a0 += s0;
            a1 += s1;
        }
    }

    /// @notice One sleeve's holdings at `sqrtPriceX96` (idle + principal + uncollected fees) and their value.
    function sleeveValueAt(
        IPoolManager pm,
        PoolId id,
        mapping(uint8 => Sleeve) storage sleeves,
        uint8 sleeveId,
        uint160 sqrtPriceX96
    ) public view returns (uint256 value, uint256 a0, uint256 a1) {
        (a0, a1) = MarkToOracle.sleeveAt(pm, id, address(this), sleeveId, sqrtPriceX96, sleeves[sleeveId]);
        value = PriceMath.value(a0, a1, sqrtPriceX96);
    }

    function _removeSlice(
        IPoolManager pm,
        PoolKey memory key,
        bytes32 salt,
        PositionRef storage p,
        uint256 shares,
        uint256 supply
    ) private returns (uint256 user0, uint256 user1, uint256 keep0, uint256 keep1) {
        uint128 lRemove = uint128(ShareMath.portion(p.liquidity, shares, supply));
        if (lRemove == 0) return (0, 0, 0, 0);
        (BalanceDelta callerDelta, BalanceDelta fees) = pm.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: p.tickLower, tickUpper: p.tickUpper, liquidityDelta: -int256(uint256(lRemove)), salt: salt
            }),
            ""
        );
        p.liquidity -= lRemove;
        uint256 f0 = uint256(int256(fees.amount0()));
        uint256 f1 = uint256(int256(fees.amount1()));
        uint256 uf0 = ShareMath.portion(f0, shares, supply);
        uint256 uf1 = ShareMath.portion(f1, shares, supply);
        user0 = uint256(int256(callerDelta.amount0())) - f0 + uf0;
        user1 = uint256(int256(callerDelta.amount1())) - f1 + uf1;
        keep0 = f0 - uf0;
        keep1 = f1 - uf1;
    }
}
