// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CurrencySettler} from "@openzeppelin/uniswap-hooks/src/utils/CurrencySettler.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

import {DarwinStorage} from "./DarwinStorage.sol";
import {PoolConfig, PoolState, Phase} from "../types/DarwinTypes.sol";
import {ShareMath} from "../libraries/ShareMath.sol";
import {PriceMath} from "../libraries/PriceMath.sol";
import {VaultLogic} from "../libraries/VaultLogic.sol";
import {LensLogic} from "../libraries/LensLogic.sol";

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

    /// @notice Deposit any mix of token0 and token1, valued at the oracle. Shares are priced against the payout NAV:
    ///         what the vault would hand out on withdrawal right now (positions at the pool-price composition), also
    ///         valued at the oracle.
    /// @dev Pricing against mark-to-oracle composition instead would leak value: an LP position's value is concave in
    ///      price, so the pool-price basket is worth at least as much at the oracle as the oracle-price basket, and a
    ///      same-block deposit + in-kind withdrawal would pocket the gap whenever pool and oracle differ. The payout NAV
    ///      is never below mark-to-oracle NAV, so this only ever favours the vault (INV-5).
    ///      Requires an Active phase, a fresh oracle, and both the spot price and the 5-minute TWAP within
    ///      `maxOracleDevBps` of the oracle.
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

        (uint160 sqrtOracle,) = _gate(id, true); // reverts if the oracle is stale or spot/TWAP deviate

        (uint160 sqrtPool,,,) = poolManager.getSlot0(id);
        uint256 nav = _nav(id, sqrtPool, sqrtOracle);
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

        (uint256 s0, uint256 s1) =
            VaultLogic.withdrawFromSleeves(poolManager, key, _sleeves[id], ps.sleeveCount, shares, supply);
        out0 += s0;
        out1 += s1;

        key.currency0.take(poolManager, to, out0, false);
        key.currency1.take(poolManager, to, out1, false);
        _settleNetWithClaims(key.currency0);
        _settleNetWithClaims(key.currency1);
        return abi.encode(out0, out1);
    }

    /*//////////////////////////////////////////////////////////////
                                VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice Vault NAV in token1 raw units at `sqrtPriceX96`: buffer + every sleeve's idle claims, position principal
    ///         (composition at `sqrtPriceX96`, not the pool price) and uncollected fees.
    function navAt(PoolId id, uint160 sqrtPriceX96) external view returns (uint256) {
        return _nav(id, sqrtPriceX96, sqrtPriceX96);
    }

    /// @dev Holdings with positions at `sqrtComposition`, valued at `sqrtValue`.
    function _nav(PoolId id, uint160 sqrtComposition, uint160 sqrtValue) internal view returns (uint256) {
        PoolState storage ps = _state[id];
        (uint256 s0, uint256 s1) = VaultLogic.sleevesAt(poolManager, id, _sleeves[id], ps.sleeveCount, sqrtComposition);
        return PriceMath.value(ps.buffer0 + s0, ps.buffer1 + s1, sqrtValue);
    }

    /// @notice One sleeve's value at `sqrtPriceX96` (the score basis): idle + principal + uncollected fees.
    function sleeveValueAt(PoolId id, uint8 sleeveId, uint160 sqrtPriceX96)
        external
        view
        returns (uint256 value, uint256 amount0, uint256 amount1)
    {
        return VaultLogic.sleeveValueAt(poolManager, id, _sleeves[id], sleeveId, sqrtPriceX96);
    }

    /// @notice Raw struct reads for `DarwinLens` (0 = PoolState, 1 = PoolConfig, 2 = Sleeve), ABI-encoded.
    function lensData(PoolId id, uint8 what, uint8 sleeveId) external view returns (bytes memory) {
        if (what == LensLogic.POOL_STATE) return LensLogic.encodeState(_state[id]);
        if (what == LensLogic.POOL_CONFIG) return LensLogic.encodeConfig(_config[id]);
        return LensLogic.encodeSleeve(_sleeves[id][sleeveId]);
    }

    /// @notice Number of sleeves ever registered in a pool (ids 0 .. n-1).
    function sleeveCount(PoolId id) external view returns (uint8) {
        return _state[id].sleeveCount;
    }

    /// @notice A sleeve's status as uint8 (0 None, 1 Probation, 2 Live, 3 Retired).
    function sleeveStatus(PoolId id, uint8 sleeveId) external view returns (uint8) {
        return uint8(_sleeves[id][sleeveId].status);
    }
}
