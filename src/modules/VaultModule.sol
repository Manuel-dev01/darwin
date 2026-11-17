// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CurrencySettler} from "@openzeppelin/uniswap-hooks/src/utils/CurrencySettler.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

import {DarwinStorage} from "./DarwinStorage.sol";
import {PoolConfig, PoolState, Sleeve, Phase, PositionRef} from "../types/DarwinTypes.sol";
import {ShareMath} from "../libraries/ShareMath.sol";
import {PriceMath} from "../libraries/PriceMath.sol";
import {MarkToOracle} from "../libraries/MarkToOracle.sol";

/// @title VaultModule
/// @notice ERC-6909 shares over a pool's hook-owned liquidity.
///         Deposits are oracle-priced and land in the buffer. Withdrawals are in kind and never read the oracle.
/// @dev ERC-20s move only here: user -> PoolManager on deposit, PoolManager -> user on withdraw.
///      Every other balance change in Darwin is an ERC-6909 claim mint or burn.
abstract contract VaultModule is DarwinStorage {
    using PoolIdLibrary for PoolKey;
    using CurrencySettler for Currency;
    using StateLibrary for IPoolManager;
    using SafeCastLib for uint256;

    /*//////////////////////////////////////////////////////////////
                                DEPOSIT
    //////////////////////////////////////////////////////////////*/

    /// @notice Deposit any mix of token0 and token1. Shares are priced at the oracle against current NAV.
    /// @dev Requires an Active phase, a fresh oracle and the pool price within `maxOracleDevBps` of the oracle.
    function deposit(PoolKey calldata key, uint256 amount0, uint256 amount1, uint256 minShares, address to)
        external
        nonReentrant
        returns (uint256 shares)
    {
        PoolId id = key.toId();
        PoolState storage ps = _state[id];
        if (!ps.initialized) revert PoolNotInitialized();
        if (ps.phase != Phase.Active) revert NotActive();
        if (amount0 == 0 && amount1 == 0) revert ZeroAmount();

        uint160 sqrtOracle = _config[id].oracle.sqrtPriceX96(); // reverts if stale
        (uint160 sqrtPool,,,) = poolManager.getSlot0(id);
        PriceMath.checkDeviation(sqrtPool, sqrtOracle, _config[id].maxOracleDevBps);

        uint256 nav = navAt(id, sqrtOracle);
        uint256 value = PriceMath.value(amount0, amount1, sqrtOracle);
        shares = ShareMath.sharesForValue(value, ps.totalShares, nav);
        if (shares == 0) revert ZeroAmount();
        if (shares < minShares) revert Slippage();

        poolManager.unlock(abi.encode(ACTION_DEPOSIT, abi.encode(key, msg.sender, amount0, amount1)));

        ps.buffer0 = (uint256(ps.buffer0) + amount0).toUint128();
        ps.buffer1 = (uint256(ps.buffer1) + amount1).toUint128();
        ps.totalShares += shares;
        _mint(to, shareId(id), shares);
        emit Deposit(id, msg.sender, to, amount0, amount1, shares);
    }

    /// @dev Inside unlock: user ERC-20 -> PoolManager, then mint the same amount as hook-owned claims. Net zero.
    function _unlockDeposit(bytes memory payload) internal {
        (PoolKey memory key, address payer, uint256 amount0, uint256 amount1) =
            abi.decode(payload, (PoolKey, address, uint256, uint256));
        key.currency0.settle(poolManager, payer, amount0, false);
        key.currency0.take(poolManager, address(this), amount0, true);
        key.currency1.settle(poolManager, payer, amount1, false);
        key.currency1.take(poolManager, address(this), amount1, true);
    }

    /*//////////////////////////////////////////////////////////////
                                WITHDRAW
    //////////////////////////////////////////////////////////////*/

    /// @notice Burn `shares` for a pro-rata slice of every component: buffer, each sleeve's idle claims, each
    ///         position's liquidity, and each position's accrued fees. Oracle-free and allowed in any phase.
    function withdraw(PoolKey calldata key, uint256 shares, uint256 min0, uint256 min1, address to)
        external
        nonReentrant
        returns (uint256 out0, uint256 out1)
    {
        PoolId id = key.toId();
        PoolState storage ps = _state[id];
        if (!ps.initialized) revert PoolNotInitialized();
        if (shares == 0) revert ZeroAmount();
        if (balanceOf[msg.sender][shareId(id)] < shares) revert InsufficientShares();

        uint256 supply = ps.totalShares; // pre-burn supply is the denominator for every slice
        _burn(msg.sender, shareId(id), shares);
        ps.totalShares = supply - shares;

        bytes memory ret = poolManager.unlock(abi.encode(ACTION_WITHDRAW, abi.encode(key, shares, supply, to)));
        (out0, out1) = abi.decode(ret, (uint256, uint256));
        if (out0 < min0 || out1 < min1) revert Slippage();
        emit Withdraw(id, msg.sender, to, shares, out0, out1);
    }

    /// @dev Inside unlock. Removes the slice of each position, gives the user principal + their slice of fees,
    ///      returns the remaining fees to the sleeve's idle claims, then pays the user and net-settles in claims.
    function _unlockWithdraw(bytes memory payload) internal returns (bytes memory) {
        (PoolKey memory key, uint256 shares, uint256 supply, address to) =
            abi.decode(payload, (PoolKey, uint256, uint256, address));
        PoolId id = key.toId();
        PoolState storage ps = _state[id];

        uint256 b0 = ShareMath.portion(ps.buffer0, shares, supply);
        uint256 b1 = ShareMath.portion(ps.buffer1, shares, supply);
        ps.buffer0 -= uint128(b0);
        ps.buffer1 -= uint128(b1);
        uint256 out0 = b0;
        uint256 out1 = b1;

        uint8 n = ps.sleeveCount;
        for (uint8 i; i < n; ++i) {
            (uint256 u0, uint256 u1) = _withdrawFromSleeve(key, i, shares, supply);
            out0 += u0;
            out1 += u1;
        }

        key.currency0.take(poolManager, to, out0, false);
        key.currency1.take(poolManager, to, out1, false);
        _settleNetWithClaims(key.currency0);
        _settleNetWithClaims(key.currency1);
        return abi.encode(out0, out1);
    }

    function _withdrawFromSleeve(PoolKey memory key, uint8 sleeveId, uint256 shares, uint256 supply)
        internal
        returns (uint256 user0, uint256 user1)
    {
        Sleeve storage s = _sleeves[key.toId()][sleeveId];
        user0 = ShareMath.portion(s.idle0, shares, supply);
        user1 = ShareMath.portion(s.idle1, shares, supply);
        uint256 idle0 = s.idle0 - user0;
        uint256 idle1 = s.idle1 - user1;

        for (uint256 j; j < s.nPos; ++j) {
            (uint256 u0, uint256 u1, uint256 k0, uint256 k1) =
                _removeSlice(key, bytes32(uint256(sleeveId)), s.pos[j], shares, supply);
            user0 += u0;
            user1 += u1;
            idle0 += k0;
            idle1 += k1;
        }
        s.idle0 = idle0.toUint128();
        s.idle1 = idle1.toUint128();
    }

    /// @dev Removes `shares/(supply+virtual)` of one position.
    /// @return user0 principal slice + the user's slice of fees (token0)
    /// @return user1 same for token1
    /// @return keep0 the fees that stay with the sleeve (token0)
    /// @return keep1 same for token1
    function _removeSlice(PoolKey memory key, bytes32 salt, PositionRef storage p, uint256 shares, uint256 supply)
        internal
        returns (uint256 user0, uint256 user1, uint256 keep0, uint256 keep1)
    {
        uint128 lRemove = uint128(ShareMath.portion(p.liquidity, shares, supply));
        if (lRemove == 0) return (0, 0, 0, 0);
        (BalanceDelta callerDelta, BalanceDelta fees) = poolManager.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: p.tickLower, tickUpper: p.tickUpper, liquidityDelta: -int256(uint256(lRemove)), salt: salt
            }),
            ""
        );
        p.liquidity -= lRemove;
        // callerDelta = principal slice + ALL fees accrued by the position
        uint256 f0 = uint256(int256(fees.amount0()));
        uint256 f1 = uint256(int256(fees.amount1()));
        uint256 uf0 = ShareMath.portion(f0, shares, supply);
        uint256 uf1 = ShareMath.portion(f1, shares, supply);
        user0 = uint256(int256(callerDelta.amount0())) - f0 + uf0;
        user1 = uint256(int256(callerDelta.amount1())) - f1 + uf1;
        keep0 = f0 - uf0;
        keep1 = f1 - uf1;
    }

    /*//////////////////////////////////////////////////////////////
                                VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice Vault NAV in token1 raw units at `sqrtPriceX96`: buffer + every sleeve's idle claims + positions.
    function navAt(PoolId id, uint160 sqrtPriceX96) public view returns (uint256 nav) {
        PoolState storage ps = _state[id];
        uint256 a0 = ps.buffer0;
        uint256 a1 = ps.buffer1;
        uint8 n = ps.sleeveCount;
        for (uint8 i; i < n; ++i) {
            Sleeve storage s = _sleeves[id][i];
            (uint256 p0, uint256 p1) = MarkToOracle.positionsAt(sqrtPriceX96, s.pos, s.nPos);
            a0 += s.idle0 + p0;
            a1 += s.idle1 + p1;
        }
        nav = PriceMath.value(a0, a1, sqrtPriceX96);
    }

    function poolState(PoolId id) external view returns (PoolState memory) {
        return _state[id];
    }

    function poolConfig(PoolId id) external view returns (PoolConfig memory) {
        return _config[id];
    }

    function totalSupply(uint256 id) external view returns (uint256) {
        return _state[PoolId.wrap(bytes32(id))].totalShares;
    }
}
