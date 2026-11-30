// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";

import {BaseTest} from "../utils/BaseTest.sol";
import {MockOracle} from "../utils/mocks/MockOracle.sol";
import {DarwinHook} from "../../src/DarwinHook.sol";
import {DarwinExtension} from "../../src/DarwinExtension.sol";
import {DarwinLens} from "../../src/periphery/DarwinLens.sol";
import {IDarwinTape} from "../../src/interfaces/IDarwinTape.sol";
import {IDarwinStrategy} from "../../src/interfaces/IDarwinStrategy.sol";
import {IOracleAdapter} from "../../src/interfaces/IOracleAdapter.sol";
import {PassiveFullRange} from "../../src/strategies/PassiveFullRange.sol";
import {VolBand} from "../../src/strategies/VolBand.sol";
import {MomentumSkew} from "../../src/strategies/MomentumSkew.sol";
import {MeanRevert} from "../../src/strategies/MeanRevert.sol";
import {PriceMath} from "../../src/libraries/PriceMath.sol";
import {PoolConfig, PoolState, Sleeve, SleeveStatus, Phase} from "../../src/types/DarwinTypes.sol";

/// @notice A curator that always sits in the tightest band the guardrails allow and chases every oracle move: it turns
///         each adverse move into realised loss.
contract TightBleeder is IDarwinStrategy {
    function proposeRanges(bytes32, int24 oracleTick, int24, int24 ts) external pure returns (RangeProposal memory r) {
        int24 a = oracleTick / ts;
        if (oracleTick < 0 && oracleTick % ts != 0) a--;
        a *= ts;
        r = RangeProposal(a - ts, a + ts, 0, 0);
    }
}

/// @notice Replay of real 5-minute ETH/USD closes (or a synthetic path) through the real hook and PoolManager.
/// @dev Assumptions, fixed before any run:
///      - Arbitrageur: rational, trades only to the edge of the fee band around the reference price, every 5 minutes.
///      - Noise: Poisson arrivals (mean 1 per 5 minutes), lognormal sizes (sigma 1), random side, sized so daily noise
///        volume is `noiseBps` of the starting vault value (5,000 = 50%).
///      - Oracle: Chainlink-like. It updates when the reference has moved 0.5% or 24 h have passed.
///      - Keeper: what DarwinReactive does. Settle and reallocate when due; rebalance every live sleeve on an oracle
///        update. A failed call (gate, rate limit) is retried at the next step.
///      - No gas costs. One pool, one deposit at the start, no later flows. Everything is valued at the reference price.
///
///      REPLAY=true FOUNDRY_PROFILE=sim forge test --match-path test/sim/Replay.t.sol -vv
contract ReplayTest is BaseTest {
    using StateLibrary for IPoolManager;
    using FixedPointMathLib for uint256;

    uint160 internal constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
    );
    uint256 internal constant STEP = 300;
    uint256 internal constant SEED_WETH = 500e18;
    uint24 internal constant FEE = 3000;

    struct Params {
        uint64 etaWad;
        uint32 rhoBps;
        uint8 sleeves; // 1 = passive only, 4 = + VolBand, Momentum, MeanRevert, 5 = + TightBleeder
        uint256 outageFrom; // step index of a 2-hour oracle outage (0 = none)
        uint256 seed;
    }

    struct Result {
        uint256 darwin; // value per share, start = 1e18
        uint256 hodl;
        uint256 epochs;
        uint256 lateSettles; // settle attempts refused by the gate
        int256 alpha; // sum over epochs of the weighted excess return (WAD)
        int256 alphaEqual;
        int256 alphaBest;
        uint256 bestSleeve;
        uint64[5] weights;
        int256[5] alphas;
        int256 trueAlpha; // sum of per-epoch markouts at the reference price
        int256 drift; // sum of the epoch-start baskets' own returns
        uint256 ethShare; // average ETH share of the vault (WAD)
        uint256 escrowBps; // performance-fee shares as a share of supply
    }

    // path
    uint256[] internal px; // USD x 1e8
    uint256 internal t0;

    // run state (storage: each step is an external call so its memory is freed)
    Params internal p;
    DarwinHook internal hook;
    DarwinExtension internal ext;
    DarwinLens internal lens;
    MockOracle internal oracle;
    PoolSwapTest internal swapper;
    MockERC20 internal weth;
    MockERC20 internal usdc;
    PoolKey internal key;
    PoolId internal pid;
    uint256 internal startValue; // USDC raw
    uint256 internal startUsdc;
    uint256 internal startShares;
    uint256 internal lastOracleUpdate;
    uint256 internal oraclePx;
    uint256 internal late;
    uint256 internal noiseMedian;
    int256 internal alphaP;
    int256 internal alphaE;
    int256[5] internal alphaS;
    // true markout: payout value against the epoch-start payout basket, both at the reference price
    uint256 internal b0;
    uint256 internal b1;
    uint256 internal bV;
    int256 internal trueAlpha;
    int256 internal drift; // return of the epoch-start baskets themselves
    uint256 internal ethShare; // sum over epochs of the basket's ETH share (WAD)
    uint256 internal marks;

    // recorded series (one entry per epoch of the recorded run)
    bool internal recording;
    uint256[] internal sT;
    uint256[] internal sPx;
    uint256[] internal sDarwin;
    uint256[] internal sHodl;
    int256[] internal sAlpha;
    int256[] internal sAlphaBest;
    int256[] internal sAlphaEqual;
    uint256[][5] internal sW;
    int256[][5] internal sA; // per-sleeve cumulative excess return

    /*//////////////////////////////////////////////////////////////
                                  PATHS
    //////////////////////////////////////////////////////////////*/

    function _loadCsv(uint256 from, uint256 to) internal {
        delete px;
        string memory f = vm.envOr("CSV", string("test/sim/data/ethusd_5m.csv"));
        vm.readLine(f); // header
        for (uint256 i; i < to; ++i) {
            string memory line = vm.readLine(f);
            if (i < from) continue;
            (uint256 ts, uint256 v) = _parse(bytes(line));
            if (i == from) t0 = ts;
            px.push(v);
        }
        vm.closeFile(f);
    }

    /// @dev "1792527300,2433.7" -> (timestamp, close x 1e8)
    function _parse(bytes memory b) internal pure returns (uint256 ts, uint256 v) {
        uint256 i;
        for (; b[i] != ","; ++i) {
            ts = ts * 10 + uint8(b[i]) - 48;
        }
        int256 dec = -1;
        for (++i; i < b.length; ++i) {
            if (b[i] == ".") {
                dec = 0;
                continue;
            }
            if (b[i] < "0" || b[i] > "9") break;
            v = v * 10 + uint8(b[i]) - 48;
            if (dec >= 0) ++dec;
        }
        v *= 10 ** uint256(8 - (dec < 0 ? int256(0) : dec));
    }

    /// @dev Synthetic: a trend of -1.2% a day for `n/2` steps, then a mean-reverting range; 3% daily volatility.
    function _regimePath(uint256 n, uint256 seed) internal {
        delete px;
        t0 = 1_792_527_300;
        int256 x; // log price relative to 2000, WAD
        int256 centre;
        for (uint256 i; i < n; ++i) {
            px.push(2000e8 * uint256(FixedPointMathLib.expWad(x)) / 1e18);
            int256 z = _normal(uint256(keccak256(abi.encode(seed, "path", i))));
            x += z * 1_767_766e9 / 1e18; // 3% / sqrt(288) per step
            if (i < n / 2) {
                x -= 41_666_666_666_667; // -1.2% / 288
                centre = x;
            } else {
                x -= (x - centre) / 36; // 3-hour mean reversion
            }
        }
    }

    /// @dev Sum of 12 uniforms minus 6: close enough to a standard normal (WAD).
    function _normal(uint256 r) internal pure returns (int256 z) {
        for (uint256 i; i < 12; ++i) {
            z += int256(uint256(uint16(r >> (i * 16))));
        }
        z = (z * 1e18) / 65_535 - 6e18;
    }

    /*//////////////////////////////////////////////////////////////
                                  SETUP
    //////////////////////////////////////////////////////////////*/

    function setUp() public {
        // needs the unbounded gas of the sim profile; see the header
        vm.skip(!vm.envOr("REPLAY", false));
        deployArtifactsAndLabel();
    }

    function _sqrtOf(uint256 price1e8) internal pure returns (uint160) {
        // token1 (USDC, 6 dec) per token0 (WETH, 18 dec), raw: price1e8 / 1e20
        return uint160(FixedPointMathLib.sqrt(FixedPointMathLib.fullMulDiv(price1e8, 1 << 192, 1e20)));
    }

    function _deploy() internal {
        vm.warp(t0);
        do {
            weth = new MockERC20("WETH", "WETH", 18);
            usdc = new MockERC20("USDC", "USDC", 6);
        } while (address(weth) >= address(usdc));
        oracle = new MockOracle(_sqrtOf(px[0]));
        oraclePx = px[0];
        lastOracleUpdate = t0;
        address hookAddr = address(FLAGS ^ (0x4444 << 144));
        DarwinExtension impl = new DarwinExtension(poolManager);
        deployCodeTo("DarwinHook.sol:DarwinHook", abi.encode(poolManager, address(this), address(impl)), hookAddr);
        hook = DarwinHook(hookAddr);
        ext = DarwinExtension(hookAddr);
        lens = new DarwinLens(hookAddr);
        swapper = new PoolSwapTest(poolManager);
        key = PoolKey(
            Currency.wrap(address(weth)),
            Currency.wrap(address(usdc)),
            LPFeeLibrary.DYNAMIC_FEE_FLAG,
            60,
            IHooks(hookAddr)
        );
        pid = key.toId();
        ext.configurePool(key, _config());
        poolManager.initialize(key, _sqrtOf(px[0]));

        weth.mint(address(this), 1e27);
        usdc.mint(address(this), 1e21);
        weth.approve(address(hook), type(uint256).max);
        usdc.approve(address(hook), type(uint256).max);
        weth.approve(address(swapper), type(uint256).max);
        usdc.approve(address(swapper), type(uint256).max);
        startUsdc = SEED_WETH * px[0] / 1e20;
        startValue = startUsdc * 2;
        startShares = hook.deposit(key, SEED_WETH, startUsdc, 0, address(this));

        IDarwinTape tape = IDarwinTape(hookAddr);
        IDarwinStrategy[5] memory s;
        s[0] = new PassiveFullRange();
        s[1] = new VolBand(tape, 1 hours, 300, 600, 6000);
        s[2] = new MomentumSkew(tape, 10 minutes, 1 hours, 1200, 240, 600, 20);
        s[3] = new MeanRevert(1200, 10, 120, 600);
        s[4] = new TightBleeder();
        for (uint256 i; i < p.sleeves; ++i) {
            ext.registerGenesisSleeve(key, address(uint160(0xC000 + i)), s[i], i == 0 ? 0 : 1000, 0);
        }
        hook.settleEpoch(key);
        while (!hook.reallocate(key, 16)) {}

        // daily noise volume = noiseBps of the vault, 288 steps, one trade a step, lognormal mean = median x e^0.5
        uint256 noiseBps = vm.envOr("NOISE_BPS", uint256(5000));
        noiseMedian = startValue * noiseBps / 10_000 / 288 * 1e18 / 1.6487e18;
    }

    function _config() internal view returns (PoolConfig memory) {
        return PoolConfig({
            oracle: IOracleAdapter(address(oracle)),
            epochLength: 1 hours,
            maxOracleDevBps: 100,
            floorBps: uint16(vm.envOr("FLOOR", uint256(50))),
            etaWad: p.etaWad,
            rhoBps: p.rhoBps,
            capacityMultiple: 20,
            maxLive: 8,
            maxProbation: 4,
            probationEpochs: 24,
            initialFee: FEE,
            minFee: 500,
            maxFee: 10_000,
            minStakeBps: 10,
            minWidth: 120,
            maxWidth: 20_000,
            maxOffset: 1200,
            minRebalanceInterval: 5 minutes,
            maxValueLossBps: 50,
            remainderWidth: int24(vm.envOr("REMAINDER", int256(0)))
        });
    }

    /*//////////////////////////////////////////////////////////////
                                   RUN
    //////////////////////////////////////////////////////////////*/

    function _run(Params memory params, bool record) internal returns (Result memory r) {
        uint256 snap = vm.snapshotState();
        p = params;
        recording = record;
        _deploy();
        uint256 n = px.length;
        for (uint256 i = 1; i < n; ++i) {
            this.step(i);
        }
        r = this.result();
        if (!record) vm.revertToState(snap); // results live in memory; a recorded run keeps its series in storage
    }

    /// One 5-minute bar: clock, oracle, arbitrage, noise, keeper.
    function step(uint256 i) external {
        vm.warp(t0 + i * STEP);
        uint256 price = px[i];
        bool outage = p.outageFrom != 0 && i >= p.outageFrom && i < p.outageFrom + 24;
        bool moved = _oracleStep(price, outage);
        _arb(_sqrtOf(price));
        _noise(i, price);
        _keeper(moved && !outage);
    }

    function _oracleStep(uint256 price, bool outage) internal returns (bool moved) {
        oracle.setFresh(!outage);
        if (outage) return false;
        uint256 diff = price > oraclePx ? price - oraclePx : oraclePx - price;
        if (diff * 200 >= oraclePx || vm.getBlockTimestamp() - lastOracleUpdate >= 1 days) {
            moved = diff * 200 >= oraclePx;
            oraclePx = price;
            lastOracleUpdate = vm.getBlockTimestamp();
            oracle.set(_sqrtOf(price));
        }
    }

    /// Trade only while profitable: to the edge of the fee band around the reference.
    function _arb(uint160 ref) internal {
        (uint160 cur,,,) = poolManager.getSlot0(pid);
        uint256 up = uint256(ref) * FixedPointMathLib.sqrt((1e6 + uint256(FEE)) * 1e30) / 1e18;
        uint256 dn = uint256(ref) * FixedPointMathLib.sqrt((1e6 - uint256(FEE)) * 1e30) / 1e18;
        if (cur > up) _swap(true, type(uint128).max / 2, uint160(up));
        else if (cur < dn) _swap(false, type(uint128).max / 2, uint160(dn));
    }

    function _noise(uint256 i, uint256 price) internal {
        uint256 r = uint256(keccak256(abi.encode(p.seed, "noise", i)));
        // Poisson(1) by inversion on a 32-bit uniform
        uint256 u = uint32(r);
        uint256 cdf = 1_580_030_168; // e^-1 x 2^32
        uint256 term = cdf;
        for (uint256 k = 1; u > cdf && k < 8; ++k) {
            _noiseTrade(uint256(keccak256(abi.encode(r, k))), price);
            term /= k;
            cdf += term;
        }
    }

    function _noiseTrade(uint256 r, uint256 price) internal {
        uint256 usd = noiseMedian * uint256(FixedPointMathLib.expWad(_normal(r >> 8))) / 1e18; // USDC raw
        bool zeroForOne = r & 1 == 0;
        uint256 amt = zeroForOne ? usd * 1e20 / price : usd;
        if (amt != 0) _swap(zeroForOne, amt, zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1);
    }

    function _swap(bool zeroForOne, uint256 amountIn, uint160 limit) internal {
        swapper.swap(
            key,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: -int256(amountIn), sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _keeper(bool oracleMoved) internal {
        PoolState memory ps = lens.poolState(pid);
        if (ps.phase == Phase.Active && vm.getBlockTimestamp() >= ps.endsAt) {
            uint64[5] memory w;
            int256[5] memory a0;
            for (uint8 i; i < p.sleeves; ++i) {
                Sleeve memory s = lens.sleeve(pid, i);
                w[i] = s.weightWad;
                a0[i] = s.cumAlphaWad;
            }
            try hook.settleEpoch(key) {
                _account(w, a0);
            } catch {
                late++;
            }
            ps = lens.poolState(pid);
        }
        if (ps.phase == Phase.Reallocating) {
            for (uint256 k; k < 4; ++k) {
                try hook.reallocate(key, 16) returns (bool done) {
                    if (done) break;
                } catch {
                    break;
                }
            }
        } else if (oracleMoved) {
            for (uint8 i; i < p.sleeves; ++i) {
                try hook.rebalanceSleeve(key, i) {} catch {}
            }
        }
    }

    /// Score the epoch that just settled: capital-weighted, equal-weighted and per-sleeve excess return.
    function _account(uint64[5] memory w, int256[5] memory a0) internal {
        int256 port;
        int256 sum;
        for (uint8 i; i < p.sleeves; ++i) {
            int256 r = lens.sleeve(pid, i).cumAlphaWad - a0[i];
            alphaS[i] += r;
            sum += r;
            port += r * int256(uint256(w[i])) / 1e18;
        }
        _mark();
        alphaP += port;
        alphaE += sum / int256(uint256(p.sleeves));
        if (!recording) return;
        sT.push(vm.getBlockTimestamp());
        uint256 price = px[(vm.getBlockTimestamp() - t0) / STEP];
        sPx.push(price);
        sDarwin.push(_index(price));
        sHodl.push(_hodl(price));
        sAlpha.push(alphaP);
        sAlphaEqual.push(alphaE);
        (int256 best,) = _best();
        sAlphaBest.push(best);
        for (uint8 i; i < 5; ++i) {
            sW[i].push(i < p.sleeves ? uint256(lens.sleeve(pid, i).weightWad) : 0);
            sA[i].push(alphaS[i]);
        }
    }

    function _best() internal view returns (int256 best, uint256 idx) {
        best = type(int256).min;
        for (uint256 i; i < p.sleeves; ++i) {
            if (alphaS[i] > best) (best, idx) = (alphaS[i], i);
        }
    }

    /// Close the markout of the epoch that just ended and open the next one.
    function _mark() internal {
        uint256 price = px[(vm.getBlockTimestamp() - t0) / STEP];
        (uint256 a0, uint256 a1) = _payout();
        uint160 sp = _sqrtOf(price);
        uint256 v = PriceMath.value(a0, a1, sp);
        if (bV != 0) {
            uint256 basket = PriceMath.value(b0, b1, sp);
            trueAlpha += (int256(v) - int256(basket)) * 1e18 / int256(bV);
            drift += (int256(basket) - int256(bV)) * 1e18 / int256(bV);
            ethShare += (v - a1) * 1e18 / v;
            marks++;
        }
        (b0, b1, bV) = (a0, a1, v);
    }

    function _payout() internal view returns (uint256 a0, uint256 a1) {
        (uint160 sqrtPool,,,) = poolManager.getSlot0(pid);
        PoolState memory ps = lens.poolState(pid);
        (a0, a1) = (ps.buffer0, ps.buffer1);
        for (uint8 i; i < ps.sleeveCount; ++i) {
            (, uint256 s0, uint256 s1) = ext.sleeveValueAt(pid, i, sqrtPool);
            a0 += s0;
            a1 += s1;
        }
    }

    /// Value per share at `price` (what a withdrawal would pay), start = 1e18.
    function _index(uint256 price) internal view returns (uint256) {
        (uint256 a0, uint256 a1) = _payout();
        uint256 v = PriceMath.value(a0, a1, _sqrtOf(price));
        return FixedPointMathLib.fullMulDiv(v * 1e18 / lens.poolState(pid).totalShares, startShares, startValue);
    }

    function _hodl(uint256 price) internal view returns (uint256) {
        return (SEED_WETH * price / 1e20 + startUsdc) * 1e18 / startValue;
    }

    function result() external view returns (Result memory r) {
        uint256 price = px[px.length - 1];
        r.darwin = _index(price);
        r.hodl = _hodl(price);
        r.epochs = lens.poolState(pid).epochIndex - 1;
        r.lateSettles = late;
        r.alpha = alphaP;
        r.alphaEqual = alphaE;
        (r.alphaBest, r.bestSleeve) = _best();
        r.trueAlpha = trueAlpha;
        r.drift = drift;
        r.ethShare = marks == 0 ? 0 : ethShare / marks;
        uint256 supply = lens.poolState(pid).totalShares;
        r.escrowBps = (supply - startShares) * 10_000 / supply;
        for (uint8 i; i < p.sleeves; ++i) {
            r.weights[i] = lens.sleeve(pid, i).weightWad;
            r.alphas[i] = alphaS[i];
        }
    }

    function _params(uint8 sleeves) internal view returns (Params memory) {
        return Params({
            etaWad: uint64(vm.envOr("ETA", uint256(3e18))),
            rhoBps: uint32(vm.envOr("RHO", uint256(100))),
            sleeves: sleeves,
            outageFrom: 0,
            seed: vm.envOr("SEED", uint256(1))
        });
    }

    /// @dev Index relative to HODL, in bps of the starting value.
    function _vsHodl(Result memory r) internal pure returns (int256) {
        return (int256(r.darwin) - int256(r.hodl)) / 1e14;
    }

    function _print(string memory name, Result memory r) internal pure {
        console2.log(name);
        console2.log(string.concat("  vs HODL bps ", vm.toString(_vsHodl(r))));
        console2.log(
            string.concat("  epochs ", vm.toString(r.epochs), ", refused settles ", vm.toString(r.lateSettles))
        );
        console2.log(
            string.concat(
                "  alpha bps: capital-weighted ",
                vm.toString(r.alpha / 1e14),
                ", equal ",
                vm.toString(r.alphaEqual / 1e14),
                ", best ",
                vm.toString(r.alphaBest / 1e14),
                " (sleeve ",
                vm.toString(r.bestSleeve),
                ")"
            )
        );
        console2.log(
            string.concat(
                "  TRUE markout bps ",
                vm.toString(r.trueAlpha / 1e14),
                ", basket drift ",
                vm.toString(r.drift / 1e14),
                ", avg ETH share bps ",
                vm.toString(r.ethShare / 1e14),
                ", fee dilution bps ",
                vm.toString(r.escrowBps)
            )
        );
        for (uint256 i; i < 5; ++i) {
            console2.log(
                string.concat(
                    "    sleeve ",
                    vm.toString(i),
                    ": alpha bps ",
                    vm.toString(r.alphas[i] / 1e14),
                    ", weight bps ",
                    vm.toString(uint256(r.weights[i]) / 1e14)
                )
            );
        }
    }

    /*//////////////////////////////////////////////////////////////
                                SCENARIOS
    //////////////////////////////////////////////////////////////*/

    /// Parameter sweep point (ETA, RHO, SEED, FROM, TO from the environment): one Darwin run, printed.
    function test_sweepPoint() public {
        vm.skip(!vm.envOr("SWEEP", false));
        _loadCsv(vm.envOr("FROM", uint256(0)), vm.envOr("TO", uint256(8640)));
        _print("sweep", _run(_params(4), false));
    }

    /// 30 days of real prices: Darwin against equal weights, passive only and HODL. Writes out/replay.json.
    function test_replayRealData() public {
        _loadCsv(0, vm.envOr("STEPS", uint256(8640)));
        Params memory eq = _params(4);
        eq.etaWad = 0;
        Result memory equal = _run(eq, false);
        Result memory passive = _run(_params(1), false);
        Result memory darwin = _run(_params(4), true);
        _print("Darwin", darwin);
        _print("Equal weight (eta 0)", equal);
        _print("Passive only", passive);
        _write("real_30d", darwin, equal, passive);
        assertGt(darwin.epochs, px.length * STEP / 1 hours * 9 / 10, "the engine stalled");
    }

    /// A curator that bleeds on every move: the allocator must take its capital away.
    /// RECORD=true writes the run's per-epoch series to out/replay_bleeder.json (used by the frontend).
    function test_bleederIsStarved() public {
        _loadCsv(0, vm.envOr("STEPS", uint256(8640)));
        bool rec = vm.envOr("RECORD", false);
        Result memory r = _run(_params(5), rec);
        _print("With a tight bleeder (sleeve 4)", r);
        if (rec) _writeSleeves("bleeder", r);
        assertLt(r.alphas[4], r.alphaEqual, "the bleeder did not bleed: the scenario proves nothing");
        assertLt(r.weights[4], 0.1e18, "the bleeder kept its capital");
    }

    /// Synthetic: 15 days of trend, then 15 days of range.
    function test_regimeChange() public {
        _regimePath(vm.envOr("STEPS", uint256(8640)), 7);
        Params memory eq = _params(4);
        eq.etaWad = 0;
        Result memory equal = _run(eq, false);
        Result memory r = _run(_params(4), false);
        _print("Regime change", r);
        _print("Regime change, equal weight", equal);
        assertGt(r.epochs, px.length * STEP / 1 hours * 9 / 10, "the engine stalled");
    }

    /// A 2-hour oracle outage mid-run pauses settlement and resumes by itself.
    function test_oracleOutage() public {
        _loadCsv(0, 864); // 3 days
        Params memory q = _params(4);
        q.outageFrom = 400;
        Result memory r = _run(q, false);
        _print("Outage", r);
        assertGt(r.lateSettles, 0, "the outage never blocked a settlement");
        assertGt(r.epochs, 60, "the engine did not recover"); // 72 hours minus the outage and retries
    }

    function _writeSleeves(string memory name, Result memory r) internal {
        string memory j = "sleeves";
        vm.serializeString(j, "scenario", name);
        vm.serializeString(j, "csv", vm.envOr("CSV", string("test/sim/data/ethusd_5m.csv")));
        vm.serializeUint(j, "noiseBps", vm.envOr("NOISE_BPS", uint256(5000)));
        vm.serializeUint(j, "etaWad", p.etaWad);
        vm.serializeUint(j, "rhoBps", p.rhoBps);
        vm.serializeUint(j, "floorBps", vm.envOr("FLOOR", uint256(50)));
        vm.serializeUint(j, "t", sT);
        vm.serializeUint(j, "priceE8", sPx);
        vm.serializeUint(j, "darwin", sDarwin);
        vm.serializeUint(j, "hodl", sHodl);
        string[5] memory names = ["passive", "volBand", "momentum", "meanRevert", "bleeder"];
        for (uint256 i; i < 5; ++i) {
            vm.serializeUint(j, string.concat("w_", names[i]), sW[i]);
            vm.serializeInt(j, string.concat("a_", names[i]), sA[i]);
        }
        vm.writeJson(vm.serializeUint(j, "epochs", r.epochs), string.concat("out/replay_", name, ".json"));
    }

    function _write(string memory name, Result memory d, Result memory e, Result memory pa) internal {
        string memory j = "replay";
        vm.serializeString(j, "scenario", name);
        vm.serializeUint(j, "noiseBps", vm.envOr("NOISE_BPS", uint256(5000)));
        vm.serializeUint(j, "etaWad", p.etaWad);
        vm.serializeUint(j, "rhoBps", p.rhoBps);
        vm.serializeUint(j, "floorBps", vm.envOr("FLOOR", uint256(50)));
        vm.serializeUint(j, "t", sT);
        vm.serializeUint(j, "priceE8", sPx);
        vm.serializeUint(j, "darwin", sDarwin);
        vm.serializeUint(j, "hodl", sHodl);
        vm.serializeInt(j, "alpha", sAlpha);
        vm.serializeInt(j, "alphaEqual", sAlphaEqual);
        vm.serializeInt(j, "alphaBest", sAlphaBest);
        string[5] memory names = ["passive", "volBand", "momentum", "meanRevert", "bleeder"];
        for (uint256 i; i < 5; ++i) {
            vm.serializeUint(j, string.concat("w_", names[i]), sW[i]);
        }
        vm.serializeUint(j, "finalDarwin", d.darwin);
        vm.serializeUint(j, "finalEqual", e.darwin);
        vm.serializeUint(j, "finalPassive", pa.darwin);
        vm.writeJson(vm.serializeUint(j, "finalHodl", d.hodl), "out/replay.json");
    }
}
