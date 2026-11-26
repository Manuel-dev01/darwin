// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {DarwinHook} from "../src/DarwinHook.sol";
import {DarwinExtension} from "../src/DarwinExtension.sol";
import {DarwinLens} from "../src/periphery/DarwinLens.sol";
import {ChainlinkOracleAdapter} from "../src/oracle/ChainlinkOracleAdapter.sol";
import {AggregatorV3Interface} from "../src/interfaces/AggregatorV3Interface.sol";
import {IDarwinTape} from "../src/interfaces/IDarwinTape.sol";
import {IDarwinStrategy} from "../src/interfaces/IDarwinStrategy.sol";
import {PoolConfig} from "../src/types/DarwinTypes.sol";
import {PassiveFullRange} from "../src/strategies/PassiveFullRange.sol";
import {VolBand} from "../src/strategies/VolBand.sol";
import {MomentumSkew} from "../src/strategies/MomentumSkew.sol";
import {MeanRevert} from "../src/strategies/MeanRevert.sol";
import {SignedRangeStrategy} from "../src/strategies/SignedRangeStrategy.sol";

/// @title DeployDarwinScript
/// @notice The whole Darwin testnet deployment in one run: extension, mined hook, lens, Chainlink adapter, two freely
///         mintable test tokens, the dynamic-fee pool, a seed deposit, four live sleeves, the genesis epoch, and one
///         curator on probation (the EIP-712 signed-range strategy driven by the agent).
/// @dev Testnet only. Sleeve 0 must be the passive expert with zero stake: a stake there would cap it, and the
///      allocator refuses a zero cap on the passive expert.
///
///      Env: `POOL_MANAGER`, `CL_ETH_USD`, `CL_USDC_USD`; optional `EPOCH_LENGTH` (s, default 1800),
///      `PROBATION_EPOCHS` (default 6), `SEED_WETH` (18-dec units, default 10 ether).
///
///      Usage:
///      forge script script/DeployDarwin.s.sol:DeployDarwinScript --rpc-url $UNICHAIN_SEPOLIA_RPC_URL \
///        --account darwin-deployer --sender <deployer> --slow --broadcast
contract DeployDarwinScript is Script {
    uint160 internal constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
    );
    /// @dev Both feeds heartbeat at 24 h on Unichain Sepolia (ETH/USD also moves on 0.5% deviation).
    uint256 internal constant MAX_AGE = 26 hours;
    int24 internal constant SPACING = 60;

    struct Deployed {
        DarwinHook hook;
        DarwinExtension ext; // the hook address, typed for the extension's functions
        DarwinLens lens;
        ChainlinkOracleAdapter oracle;
        MockERC20 weth;
        MockERC20 usdc;
        PoolKey key;
        PoolId id;
        IDarwinStrategy[5] strategies; // passive, volBand, momentum, meanRevert, signed
    }

    function run() external returns (Deployed memory d) {
        require(block.chainid == 1301 || block.chainid == 31337, "DeployDarwin: testnet only");
        IPoolManager pm = IPoolManager(vm.envAddress("POOL_MANAGER"));
        address me = msg.sender;

        vm.startBroadcast();
        DarwinExtension impl = new DarwinExtension(pm);
        vm.stopBroadcast();
        bytes memory args = abi.encode(pm, me, address(impl));
        (address expected, bytes32 salt) = HookMiner.find(CREATE2_FACTORY, FLAGS, type(DarwinHook).creationCode, args);

        vm.startBroadcast();
        d.hook = new DarwinHook{salt: salt}(pm, me, address(impl));
        require(address(d.hook) == expected, "DeployDarwin: hook address mismatch");
        d.ext = DarwinExtension(address(d.hook));
        d.lens = new DarwinLens(address(d.hook));
        _market(d, pm);
        uint256 shares = _seed(d, me);
        _genesis(d, me, shares);
        vm.stopBroadcast();

        _report(d, address(impl));
    }

    /// @dev Tokens, oracle and the pool, opened at the Chainlink price.
    function _market(Deployed memory d, IPoolManager pm) internal {
        d.weth = new MockERC20("Darwin Test WETH", "dWETH", 18);
        d.usdc = new MockERC20("Darwin Test USDC", "dUSDC", 6);
        bool wethIs0 = address(d.weth) < address(d.usdc);
        AggregatorV3Interface eth = AggregatorV3Interface(vm.envAddress("CL_ETH_USD"));
        AggregatorV3Interface usd = AggregatorV3Interface(vm.envAddress("CL_USDC_USD"));
        d.oracle = new ChainlinkOracleAdapter(
            wethIs0 ? eth : usd,
            wethIs0 ? usd : eth,
            wethIs0 ? 18 : 6,
            wethIs0 ? 6 : 18,
            MAX_AGE,
            MAX_AGE,
            AggregatorV3Interface(address(0)),
            0
        );
        (address t0, address t1) = wethIs0 ? (address(d.weth), address(d.usdc)) : (address(d.usdc), address(d.weth));
        d.key = PoolKey(
            Currency.wrap(t0), Currency.wrap(t1), LPFeeLibrary.DYNAMIC_FEE_FLAG, SPACING, IHooks(address(d.hook))
        );
        d.id = d.key.toId();
        d.ext.configurePool(d.key, _config(d));
        pm.initialize(d.key, d.oracle.sqrtPriceX96());
    }

    function _config(Deployed memory d) internal view returns (PoolConfig memory) {
        return PoolConfig({
            oracle: d.oracle,
            epochLength: uint32(vm.envOr("EPOCH_LENGTH", uint256(1800))),
            maxOracleDevBps: 100,
            // allocator settings from the replay (test/sim/RESULTS.md): the old 5% floor / 10 bps clip never starved a
            // losing curator
            floorBps: 50,
            etaWad: 3e18,
            rhoBps: 100,
            capacityMultiple: 20,
            maxLive: 8,
            maxProbation: 4,
            probationEpochs: uint16(vm.envOr("PROBATION_EPOCHS", uint256(6))),
            initialFee: 3000,
            minFee: 500,
            maxFee: 10_000,
            minStakeBps: 10,
            minWidth: 120,
            maxWidth: 20_000,
            maxOffset: 1200,
            minRebalanceInterval: 5 minutes,
            maxValueLossBps: 50,
            remainderWidth: int24(vm.envOr("REMAINDER_WIDTH", int256(0)))
        });
    }

    /// @dev Mint and deposit a balanced seed (both tokens worth the same at the oracle).
    function _seed(Deployed memory d, address me) internal returns (uint256 shares) {
        uint256 w = vm.envOr("SEED_WETH", uint256(10 ether));
        (, int256 ethUsd,,,) = AggregatorV3Interface(vm.envAddress("CL_ETH_USD")).latestRoundData();
        uint256 u = FullMath.mulDiv(w, uint256(ethUsd), 1e20); // 18-dec ETH x 8-dec USD -> 6-dec USDC
        d.weth.mint(me, w * 100); // the rest funds the flow bot
        d.usdc.mint(me, u * 100);
        d.weth.approve(address(d.hook), type(uint256).max);
        d.usdc.approve(address(d.hook), type(uint256).max);
        bool wethIs0 = Currency.unwrap(d.key.currency0) == address(d.weth);
        shares = d.hook.deposit(d.key, wethIs0 ? w : u, wethIs0 ? u : w, 0, me);
    }

    /// @dev Four live sleeves, the genesis epoch (claims-only capital placement), then one curator on probation.
    function _genesis(Deployed memory d, address me, uint256 shares) internal {
        IDarwinTape tape = IDarwinTape(address(d.hook));
        d.strategies[0] = new PassiveFullRange();
        d.strategies[1] = new VolBand(tape, 1 hours, 300, 600, 6000);
        d.strategies[2] = new MomentumSkew(tape, 10 minutes, 1 hours, 1200, 240, 600, 20);
        d.strategies[3] = new MeanRevert(1200, 10, 120, 600);
        d.strategies[4] = new SignedRangeStrategy(me, 600);

        uint128 stake = uint128(shares / 50); // 2% each: at k = 20 a curator may direct up to 40% of the vault
        d.ext.registerGenesisSleeve(d.key, me, d.strategies[0], 0, 0);
        for (uint256 i = 1; i < 4; ++i) {
            d.ext.registerGenesisSleeve(d.key, me, d.strategies[i], 1000, stake);
        }
        d.hook.settleEpoch(d.key);
        d.hook.reallocate(d.key, 8);
        d.ext.registerSleeve(d.key, d.strategies[4], 1000, stake);
    }

    function _report(Deployed memory d, address impl) internal {
        console2.log("DarwinHook", address(d.hook));
        console2.log("DarwinExtension", impl);
        console2.log("DarwinLens", address(d.lens));
        console2.log("ChainlinkOracleAdapter", address(d.oracle));
        console2.log("dWETH", address(d.weth));
        console2.log("dUSDC", address(d.usdc));
        console2.log("poolId");
        console2.logBytes32(PoolId.unwrap(d.id));

        string memory j = "darwin";
        vm.serializeUint(j, "chainId", block.chainid);
        vm.serializeAddress(j, "hook", address(d.hook));
        vm.serializeAddress(j, "extension", impl);
        vm.serializeAddress(j, "lens", address(d.lens));
        vm.serializeAddress(j, "oracle", address(d.oracle));
        vm.serializeAddress(j, "weth", address(d.weth));
        vm.serializeAddress(j, "usdc", address(d.usdc));
        vm.serializeAddress(j, "currency0", Currency.unwrap(d.key.currency0));
        vm.serializeAddress(j, "currency1", Currency.unwrap(d.key.currency1));
        vm.serializeBytes32(j, "poolId", PoolId.unwrap(d.id));
        vm.serializeAddress(j, "passive", address(d.strategies[0]));
        vm.serializeAddress(j, "volBand", address(d.strategies[1]));
        vm.serializeAddress(j, "momentum", address(d.strategies[2]));
        vm.serializeAddress(j, "meanRevert", address(d.strategies[3]));
        string memory out = vm.serializeAddress(j, "signed", address(d.strategies[4]));
        vm.writeJson(out, vm.envOr("DEPLOY_OUT", string("deployments/1301.json")));
    }
}
