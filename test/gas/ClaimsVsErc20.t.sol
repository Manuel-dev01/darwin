// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {BaseTest} from "../utils/BaseTest.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

/// @notice Moves liquidity between "sleeves" (salted positions in one pool) inside one `unlock`, and settles the
///         resulting token deltas in one of three ways.
contract SleeveMover is IUnlockCallback {
    using TransientStateLibrary for IPoolManager;

    enum Mode {
        Claims, // Darwin: net-settle each currency once, as ERC-6909 claims (mint / burn), no ERC-20 transfer
        NetErc20, // net-settle each currency once, with an ERC-20 transfer
        PerMoveErc20 // settle every liquidity change on its own, with ERC-20 transfers (one vault per manager)
    }

    struct Move {
        int24 fromLower;
        int24 fromUpper;
        bytes32 fromSalt;
        int24 toLower;
        int24 toUpper;
        bytes32 toSalt;
        int256 liquidity;
    }

    IPoolManager public immutable pm;
    PoolKey public key;

    constructor(IPoolManager pm_, PoolKey memory key_) {
        pm = pm_;
        key = key_;
    }

    function run(Mode mode, Move[] calldata moves) external {
        pm.unlock(abi.encode(mode, moves));
    }

    /// @dev Seed positions and a claims buffer, paid in ERC-20 once (this is the vault's deposit, not a move).
    function seed(Move[] calldata positions, uint256 claims0, uint256 claims1) external {
        pm.unlock(abi.encode(type(uint8).max, abi.encode(positions, claims0, claims1)));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(pm), "pm");
        if (uint8(data[31]) == type(uint8).max) return _seed(data);
        (Mode mode, Move[] memory moves) = abi.decode(data, (Mode, Move[]));
        for (uint256 i; i < moves.length; ++i) {
            Move memory m = moves[i];
            _modify(m.fromLower, m.fromUpper, m.fromSalt, -m.liquidity);
            if (mode == Mode.PerMoveErc20) _settleErc20();
            _modify(m.toLower, m.toUpper, m.toSalt, m.liquidity);
            if (mode == Mode.PerMoveErc20) _settleErc20();
        }
        if (mode == Mode.Claims) _settleClaims();
        else if (mode == Mode.NetErc20) _settleErc20();
        return "";
    }

    function _seed(bytes calldata data) internal returns (bytes memory) {
        (, bytes memory inner) = abi.decode(data, (uint8, bytes));
        (Move[] memory ps, uint256 c0, uint256 c1) = abi.decode(inner, (Move[], uint256, uint256));
        for (uint256 i; i < ps.length; ++i) {
            _modify(ps[i].toLower, ps[i].toUpper, ps[i].toSalt, ps[i].liquidity);
        }
        pm.mint(address(this), key.currency0.toId(), c0);
        pm.mint(address(this), key.currency1.toId(), c1);
        _settleErc20();
        return "";
    }

    function _modify(int24 lower, int24 upper, bytes32 salt, int256 delta) internal {
        pm.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: lower, tickUpper: upper, liquidityDelta: delta, salt: salt}), ""
        );
    }

    function _settleClaims() internal {
        _claims(key.currency0);
        _claims(key.currency1);
    }

    function _claims(Currency c) internal {
        int256 d = pm.currencyDelta(address(this), c);
        if (d > 0) pm.mint(address(this), c.toId(), uint256(d));
        else if (d < 0) pm.burn(address(this), c.toId(), uint256(-d));
    }

    function _settleErc20() internal {
        _erc20(key.currency0);
        _erc20(key.currency1);
    }

    function _erc20(Currency c) internal {
        int256 d = pm.currencyDelta(address(this), c);
        if (d > 0) {
            pm.take(c, address(this), uint256(d));
        } else if (d < 0) {
            pm.sync(c);
            MockERC20(Currency.unwrap(c)).transfer(address(pm), uint256(-d));
            pm.settle();
        }
    }
}

/// @notice What claims-only reallocation saves. The same capital moves between curators' salted positions in one
///         pool, settled as ERC-6909 claims (Darwin), as one net ERC-20 settlement per currency, or as an ERC-20
///         settlement per liquidity change (what separate vaults per manager pay). The liquidity changes themselves
///         are identical in all three, so the difference is the settlement alone.
contract ClaimsVsErc20Test is BaseTest {
    IPoolManager internal pm;
    PoolKey internal key;
    SleeveMover internal mover;
    MockERC20 internal t0;
    MockERC20 internal t1;

    int256 internal constant L = 1e21;

    function setUp() public {
        deployArtifactsAndLabel(); // the canonical v4 PoolManager bytecode
        pm = poolManager;
        MockERC20 a = new MockERC20("A", "A", 18);
        MockERC20 b = new MockERC20("B", "B", 18);
        (t0, t1) = address(a) < address(b) ? (a, b) : (b, a);
        key = PoolKey(Currency.wrap(address(t0)), Currency.wrap(address(t1)), 3000, 60, IHooks(address(0)));
        pm.initialize(key, TickMath.getSqrtPriceAtTick(0));
        mover = new SleeveMover(pm, key);
        t0.mint(address(mover), 1e30);
        t1.mint(address(mover), 1e30);

        // eight sleeves with different ranges around the price, plus a claims buffer
        SleeveMover.Move[] memory ps = new SleeveMover.Move[](8);
        for (uint256 i; i < 8; ++i) {
            int24 w = int24(int256(i + 1)) * 240;
            ps[i] = SleeveMover.Move(0, 0, 0, -w, w, bytes32(i), L);
        }
        mover.seed(ps, 1e26, 1e26);
    }

    /// @dev `n` moves, each from sleeve i to sleeve i + 4 (different widths, so token amounts differ per move).
    function _moves(uint256 n) internal pure returns (SleeveMover.Move[] memory ms) {
        ms = new SleeveMover.Move[](n);
        for (uint256 i; i < n; ++i) {
            int24 wf = int24(int256(i + 1)) * 240;
            int24 wt = int24(int256(i + 5)) * 240;
            ms[i] = SleeveMover.Move(-wf, wf, bytes32(i), -wt, wt, bytes32(i + 4), L / 4);
        }
    }

    function _gas(SleeveMover.Mode mode, uint256 n, string memory name) internal returns (uint256 used) {
        SleeveMover.Move[] memory ms = _moves(n);
        mover.run(mode, ms);
        used = vm.snapshotGasLastCall(name);
    }

    /// forge-config: default.isolate = true
    function test_claims_1move() public {
        emit log_named_uint("claims, 1 move", _gas(SleeveMover.Mode.Claims, 1, "claims_1move"));
    }

    /// forge-config: default.isolate = true
    function test_netErc20_1move() public {
        emit log_named_uint("net ERC-20, 1 move", _gas(SleeveMover.Mode.NetErc20, 1, "netErc20_1move"));
    }

    /// forge-config: default.isolate = true
    function test_perMoveErc20_1move() public {
        emit log_named_uint("per-move ERC-20, 1 move", _gas(SleeveMover.Mode.PerMoveErc20, 1, "perMoveErc20_1move"));
    }

    /// forge-config: default.isolate = true
    function test_claims_4moves() public {
        emit log_named_uint("claims, 4 moves", _gas(SleeveMover.Mode.Claims, 4, "claims_4moves"));
    }

    /// forge-config: default.isolate = true
    function test_netErc20_4moves() public {
        emit log_named_uint("net ERC-20, 4 moves", _gas(SleeveMover.Mode.NetErc20, 4, "netErc20_4moves"));
    }

    /// forge-config: default.isolate = true
    function test_perMoveErc20_4moves() public {
        emit log_named_uint("per-move ERC-20, 4 moves", _gas(SleeveMover.Mode.PerMoveErc20, 4, "perMoveErc20_4moves"));
    }

    /// @notice Same state, all three settlements, compared directly: claims never cost more, and move no ERC-20.
    function test_claimsAreCheapestAndTransferFree() public {
        uint256 snap = vm.snapshotState();
        uint256 b0 = t0.balanceOf(address(pm));
        uint256 b1 = t1.balanceOf(address(pm));
        uint256 g = gasleft();
        mover.run(SleeveMover.Mode.Claims, _moves(4));
        uint256 claims = g - gasleft();
        assertEq(t0.balanceOf(address(pm)), b0, "claims mode moved token0");
        assertEq(t1.balanceOf(address(pm)), b1, "claims mode moved token1");

        vm.revertToState(snap);
        g = gasleft();
        mover.run(SleeveMover.Mode.NetErc20, _moves(4));
        uint256 net = g - gasleft();

        vm.revertToState(snap);
        g = gasleft();
        mover.run(SleeveMover.Mode.PerMoveErc20, _moves(4));
        uint256 perMove = g - gasleft();

        assertLt(claims, net, "claims cheaper than a net ERC-20 settlement");
        assertLt(net, perMove, "net settlement cheaper than per-move");
    }
}
