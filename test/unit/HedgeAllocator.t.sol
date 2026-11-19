// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {HedgeAllocator} from "../../src/libraries/HedgeAllocator.sol";

contract HedgeAllocatorTest is Test {
    uint256 constant WAD = 1e18;
    uint64 constant NOCAP = type(uint64).max;

    HedgeAllocator.Params p = HedgeAllocator.Params({etaWad: 0.2e18, rhoBps: 10, floorBps: 500});

    // ------------------------------------------------------------------ helpers

    function _run(uint64[] memory w, int256[] memory r, uint64[] memory c)
        internal
        view
        returns (uint64[] memory next, uint64 un)
    {
        return HedgeAllocator.update(w, r, c, p);
    }

    function _caps(uint256 n, uint64 v) internal pure returns (uint64[] memory c) {
        c = new uint64[](n);
        for (uint256 i; i < n; ++i) {
            c[i] = v;
        }
    }

    function _returns(uint256 n, int256 v) internal pure returns (int256[] memory r) {
        r = new int256[](n);
        for (uint256 i; i < n; ++i) {
            r[i] = v;
        }
    }

    function _w4(uint64 a, uint64 b, uint64 c, uint64 d) internal pure returns (uint64[] memory w) {
        w = new uint64[](4);
        (w[0], w[1], w[2], w[3]) = (a, b, c, d);
    }

    function _r4(int256 a, int256 b, int256 c, int256 d) internal pure returns (int256[] memory r) {
        r = new int256[](4);
        (r[0], r[1], r[2], r[3]) = (a, b, c, d);
    }

    function _sum(uint64[] memory w) internal pure returns (uint256 s) {
        for (uint256 i; i < w.length; ++i) {
            s += w[i];
        }
    }

    function _capOf(uint64 c) internal pure returns (uint256) {
        return c < WAD ? c : WAD;
    }

    /// @dev Checks every documented guarantee of one `update` result.
    function _checkInvariants(uint64[] memory c, uint16 floorBps, uint64[] memory next, uint64 un) internal pure {
        uint256 n = next.length;
        assertEq(_sum(next) + un, WAD, "sum(next) + unallocated == 1e18");
        uint256 share = HedgeAllocator.floorShare(n, floorBps);
        bool allAtCap = true;
        for (uint256 i; i < n; ++i) {
            uint256 cap = _capOf(c[i]);
            assertLe(next[i], cap, "next <= cap");
            assertGe(next[i], share < cap ? share : cap, "next >= min(floor share, cap)");
            if (next[i] != cap) allAtCap = false;
        }
        assertGt(next[0], 0, "passive expert > 0");
        // unallocated beyond rounding dust only when every sleeve is pinned at its cap
        if (un >= n) assertTrue(allAtCap, "unallocated only when all capped");
    }

    /// @dev Random but valid inputs: N in [1, 8], normalised weights (some zero), returns in [-5%, +5%], mixed caps.
    function _randomInputs(uint256 seed)
        internal
        pure
        returns (uint64[] memory w, int256[] memory r, uint64[] memory c, HedgeAllocator.Params memory q)
    {
        uint256 n = bound(seed, 1, 8);
        w = new uint64[](n);
        r = new int256[](n);
        c = new uint64[](n);
        uint256[] memory raw = new uint256[](n);
        uint256 rawSum;
        for (uint256 i; i < n; ++i) {
            uint256 h = uint256(keccak256(abi.encode(seed, i)));
            raw[i] = (h & 3) == 0 ? 0 : (h >> 8) % WAD; // ~25% newly promoted sleeves with zero weight
            rawSum += raw[i];
            r[i] = int256((h >> 72) % 0.1e18 + 1) - 0.05e18;
            uint256 mode = (h >> 136) & 3;
            if (mode == 0) c[i] = NOCAP;
            else if (mode == 1) c[i] = uint64(WAD);
            else c[i] = uint64((h >> 144) % WAD + 1);
        }
        for (uint256 i; i < n; ++i) {
            w[i] = rawSum == 0 ? 0 : uint64((raw[i] * WAD) / rawSum);
        }
        uint256 hp = uint256(keccak256(abi.encode(seed, "params")));
        q = HedgeAllocator.Params({
            etaWad: uint64(hp % 5e18),
            rhoBps: uint32(((hp >> 64) % 1000) + 1),
            floorBps: uint16(((hp >> 96) % 10_000) + 1)
        });
    }

    // ------------------------------------------------------------------ helpers under test

    function test_initialWeights_equalWithDustToPassive() public pure {
        uint64[] memory w = HedgeAllocator.initialWeights(3);
        assertEq(w[1], 333_333_333_333_333_333);
        assertEq(w[2], 333_333_333_333_333_333);
        assertEq(w[0], 333_333_333_333_333_334);
        assertEq(_sum(w), WAD);
        for (uint256 n = 1; n <= 8; ++n) {
            assertEq(_sum(HedgeAllocator.initialWeights(n)), WAD);
        }
    }

    function test_scaledReward_scalesAndClips() public pure {
        assertEq(HedgeAllocator.scaledReward(0.0005e18, 10), 0.5e18); // +5 bps of a 10 bps scale
        assertEq(HedgeAllocator.scaledReward(-0.0005e18, 10), -0.5e18);
        assertEq(HedgeAllocator.scaledReward(0.001e18, 10), 1e18);
        assertEq(HedgeAllocator.scaledReward(0.5e18, 10), 1e18);
        assertEq(HedgeAllocator.scaledReward(-0.5e18, 10), -1e18);
        assertEq(HedgeAllocator.scaledReward(type(int256).max, 1), 1e18);
        assertEq(HedgeAllocator.scaledReward(type(int256).min, 1), -1e18);
        assertEq(HedgeAllocator.scaledReward(0, 10), 0);
    }

    function testFuzz_scaledReward_boundedAndMonotone(int256 a, int256 b, uint32 rho) public pure {
        rho = uint32(bound(rho, 1, type(uint32).max));
        if (a > b) (a, b) = (b, a);
        int256 sa = HedgeAllocator.scaledReward(a, rho);
        int256 sb = HedgeAllocator.scaledReward(b, rho);
        assertLe(sa, 1e18);
        assertGe(sa, -1e18);
        assertLe(sa, sb);
    }

    // ------------------------------------------------------------------ core update

    function test_equalReturns_keepEqualWeights() public view {
        uint64[] memory w = HedgeAllocator.initialWeights(4);
        (uint64[] memory next, uint64 un) = _run(w, _returns(4, 0.0007e18), _caps(4, NOCAP));
        assertEq(un, 0);
        assertEq(next[1], next[2]);
        assertEq(next[2], next[3]);
        assertApproxEqAbs(next[0], next[1], 4, "index 0 differs only by dust");
        assertApproxEqAbs(next[1], 0.25e18, 4);
    }

    function test_hedgeStep_matchesClosedForm() public view {
        uint64[] memory w = HedgeAllocator.initialWeights(4);
        (uint64[] memory next,) = _run(w, _r4(0, 0.001e18, -0.001e18, 0), _caps(4, NOCAP));
        // q_i ∝ e^{0.2 r~_i}; w' = 0.95 q + 0.0125
        // closed form evaluated off-chain: e^0.2 = 1.22140275816017, e^-0.2 = 0.81873075307798
        uint256 s = 1e18 + 1_221_402_758_160_170_000 + 818_730_753_077_981_800 + 1e18;
        assertApproxEqRel(next[1], (0.95e18 * 1_221_402_758_160_170_000) / s + 0.0125e18, 1e9);
        assertApproxEqRel(next[2], (0.95e18 * 818_730_753_077_981_800) / s + 0.0125e18, 1e9);
        assertApproxEqRel(next[3], (0.95e18 * 1e18) / s + 0.0125e18, 1e9);
        assertGt(next[1], next[3]);
        assertGt(next[3], next[2]);
    }

    function test_newSleeve_zeroWeight_startsAtFloor() public view {
        uint64[] memory w = _w4(0.5e18, 0.3e18, 0.2e18, 0);
        (uint64[] memory next, uint64 un) = _run(w, _returns(4, 0), _caps(4, NOCAP));
        assertEq(un, 0);
        assertEq(next[3], 0.0125e18, "new sleeve gets exactly gamma / N");
        assertEq(next[1], 0.95e18 * 3 / 10 + 0.0125e18);
        assertEq(next[2], 0.95e18 * 2 / 10 + 0.0125e18);
        assertEq(_sum(next), WAD);
    }

    function test_allZeroWeights_uniform() public view {
        (uint64[] memory next, uint64 un) = _run(new uint64[](4), _r4(0.01e18, -0.01e18, 0, 0), _caps(4, NOCAP));
        assertEq(un, 0);
        for (uint256 i; i < 4; ++i) {
            assertApproxEqAbs(next[i], 0.25e18, 4);
        }
    }

    function test_singleSleeve_takesEverything() public view {
        uint64[] memory w = new uint64[](1);
        w[0] = 0.4e18;
        (uint64[] memory next, uint64 un) = _run(w, _returns(1, -0.05e18), _caps(1, NOCAP));
        assertEq(next[0], WAD);
        assertEq(un, 0);
        (next, un) = _run(w, _returns(1, 0), _caps(1, 0.6e18));
        assertEq(next[0], 0.6e18);
        assertEq(un, 0.4e18);
    }

    function test_etaZero_onlyFloorMixing() public {
        p.etaWad = 0;
        uint64[] memory w = _w4(0.7e18, 0.1e18, 0.1e18, 0.1e18);
        (uint64[] memory next, uint64 un) = _run(w, _r4(0.05e18, -0.05e18, 0.01e18, 0), _caps(4, NOCAP));
        assertEq(un, 0);
        assertEq(next[0], 0.95e18 * 7 / 10 + 0.0125e18);
        for (uint256 i = 1; i < 4; ++i) {
            assertEq(next[i], 0.95e18 / 10 + 0.0125e18);
        }
    }

    function test_largeEta_noOverflow() public {
        p.etaWad = type(uint64).max; // ~18.45: factors span ~1e-8 .. ~1e8
        uint64[] memory w = _w4(0.01e18, 0.97e18, 0.01e18, 0.01e18);
        int256[] memory r = _r4(type(int256).max, type(int256).min, 0, type(int256).max);
        (uint64[] memory next, uint64 un) = _run(w, r, _caps(4, NOCAP));
        _checkInvariants(_caps(4, NOCAP), p.floorBps, next, un);
        assertGe(next[1], 0.0125e18);
        assertApproxEqAbs(next[1], 0.0125e18, 1e6, "the big loser collapses to its floor");
        assertApproxEqAbs(next[0], next[3], 4, "the two winners split the rest");

        // weight 1 wei against 1e18 - 3: e^(2 * 18.45) ~ 1e16 is not enough to overturn a 1e18 ratio
        (next, un) = _run(_w4(1, 1e18 - 3, 1, 1), r, _caps(4, NOCAP));
        _checkInvariants(_caps(4, NOCAP), p.floorBps, next, un);

        p.etaWad = 5e18;
        (next, un) = _run(HedgeAllocator.initialWeights(4), _r4(0.05e18, -0.05e18, 0, 0), _caps(4, NOCAP));
        _checkInvariants(_caps(4, NOCAP), p.floorBps, next, un);
        assertGt(next[0], 0.949e18); // 0.95 * 148.4 / 150.4 + 0.0125
    }

    function test_clipping_saturatesAtRho() public view {
        uint64[] memory w = HedgeAllocator.initialWeights(4);
        uint64[] memory c = _caps(4, NOCAP);
        (uint64[] memory atRho,) = _run(w, _r4(0.001e18, -0.001e18, 0, 0.0005e18), c);
        (uint64[] memory beyond,) = _run(w, _r4(0.05e18, -3e18, 0, 0.0005e18), c);
        for (uint256 i; i < 4; ++i) {
            assertEq(atRho[i], beyond[i]);
        }
    }

    function test_floorBpsFull_isUniform() public {
        p.floorBps = 10_000;
        (uint64[] memory next,) = _run(_w4(0.97e18, 0.01e18, 0.01e18, 0.01e18), _r4(0.05e18, 0, 0, 0), _caps(4, NOCAP));
        for (uint256 i; i < 4; ++i) {
            assertEq(next[i], 0.25e18);
        }
    }

    // ------------------------------------------------------------------ caps / water-fill

    function test_oneCapped_excessRedistributedProportionally() public {
        p.etaWad = 0;
        uint64[] memory w = _w4(0.4e18, 0.4e18, 0.1e18, 0.1e18);
        uint64[] memory c = _caps(4, NOCAP);
        c[1] = 0.2e18;
        (uint64[] memory next, uint64 un) = _run(w, _returns(4, 0), c);
        // w' = [0.3925, 0.3925, 0.1075, 0.1075]; sleeve 1 pinned at 0.2, the other 0.8 split 0.3925 : 0.1075 : 0.1075
        assertEq(un, 0);
        assertEq(next[1], 0.2e18);
        uint256 b = 0.3925e18 + 0.1075e18 * 2;
        assertApproxEqAbs(next[0], (0.3925e18 * 0.8e18) / b, 2);
        assertEq(next[2], (0.1075e18 * 0.8e18) / b);
        assertEq(next[3], next[2]);
        assertEq(_sum(next), WAD);
    }

    function test_cascadingCaps() public {
        p.etaWad = 0;
        uint64[] memory w = _w4(0.1e18, 0.6e18, 0.25e18, 0.05e18);
        uint64[] memory c = _caps(4, NOCAP);
        c[1] = 0.3e18;
        c[2] = 0.3e18; // only binds after sleeve 1's excess flows in
        (uint64[] memory next, uint64 un) = _run(w, _returns(4, 0), c);
        assertEq(next[1], 0.3e18);
        assertEq(next[2], 0.3e18);
        assertEq(un, 0);
        // the remaining 0.4 splits 0.1075 : 0.06 between sleeves 0 and 3
        assertApproxEqAbs(next[3], uint256(0.06e18 * 0.4e18) / uint256(0.1075e18 + 0.06e18), 1);
        assertEq(_sum(next), WAD);
    }

    function test_allCapped_unallocatedIsShortfall() public view {
        uint64[] memory c = new uint64[](4);
        (c[0], c[1], c[2], c[3]) = (0.3e18, 0.2e18, 0.15e18, 0.1e18);
        (uint64[] memory next, uint64 un) = _run(HedgeAllocator.initialWeights(4), _r4(0, 0.001e18, 0, 0), c);
        for (uint256 i; i < 4; ++i) {
            assertEq(next[i], c[i]);
        }
        assertEq(un, WAD - 0.75e18);
        assertGt(un, 0);
    }

    function test_capBelowFloor_getsCap() public view {
        uint64[] memory c = _caps(4, NOCAP);
        c[2] = 0.001e18; // below gamma / N = 0.0125
        (uint64[] memory next, uint64 un) = _run(HedgeAllocator.initialWeights(4), _returns(4, 0), c);
        assertEq(next[2], 0.001e18);
        assertEq(un, 0);
        assertEq(_sum(next), WAD);
    }

    function test_passiveAtCap_dustGoesToUnallocated() public {
        p.etaWad = 0;
        // 3 sleeves at 1/3 each: w' renormalises with dust, passive cap is exactly its share
        uint64[] memory w = new uint64[](3);
        (w[0], w[1], w[2]) = (333_333_333_333_333_334, 333_333_333_333_333_333, 333_333_333_333_333_333);
        uint64[] memory c = _caps(3, NOCAP);
        (uint64[] memory free,) = HedgeAllocator.update(w, _returns(3, 0), c, p);
        c[0] = free[0] - 1;
        (uint64[] memory next, uint64 un) = HedgeAllocator.update(w, _returns(3, 0), c, p);
        assertEq(next[0], c[0]);
        assertEq(_sum(next) + un, WAD);
        assertLe(un, 3, "only dust is unallocated");
    }

    // ------------------------------------------------------------------ reverts

    function test_revert_badInputs() public {
        uint64[] memory w = HedgeAllocator.initialWeights(4);
        int256[] memory r = _returns(4, 0);
        uint64[] memory c = _caps(4, NOCAP);

        vm.expectRevert(abi.encodeWithSelector(HedgeAllocator.SleeveCount.selector, 0));
        HedgeAllocator.update(new uint64[](0), new int256[](0), new uint64[](0), p);

        vm.expectRevert(abi.encodeWithSelector(HedgeAllocator.SleeveCount.selector, 9));
        HedgeAllocator.update(new uint64[](9), new int256[](9), _caps(9, NOCAP), p);

        vm.expectRevert(HedgeAllocator.LengthMismatch.selector);
        HedgeAllocator.update(w, _returns(3, 0), c, p);

        vm.expectRevert(HedgeAllocator.LengthMismatch.selector);
        HedgeAllocator.update(w, r, _caps(5, NOCAP), p);

        vm.expectRevert(HedgeAllocator.InvalidParams.selector);
        HedgeAllocator.update(w, r, c, HedgeAllocator.Params(0.2e18, 0, 500));

        vm.expectRevert(HedgeAllocator.InvalidParams.selector);
        HedgeAllocator.update(w, r, c, HedgeAllocator.Params(0.2e18, 10, 0));

        vm.expectRevert(HedgeAllocator.InvalidParams.selector);
        HedgeAllocator.update(w, r, c, HedgeAllocator.Params(0.2e18, 10, 10_001));

        w[1] += 1;
        vm.expectRevert(abi.encodeWithSelector(HedgeAllocator.WeightsExceedWad.selector, WAD + 1));
        HedgeAllocator.update(w, r, c, p);
        w[1] -= 1;

        c[0] = 0;
        vm.expectRevert(HedgeAllocator.ZeroPassiveCap.selector);
        HedgeAllocator.update(w, r, c, p);
    }

    // ------------------------------------------------------------------ fuzz

    function testFuzz_sumAndCapInvariants(uint256 seed) public pure {
        (uint64[] memory w, int256[] memory r, uint64[] memory c, HedgeAllocator.Params memory q) = _randomInputs(seed);
        (uint64[] memory next, uint64 un) = HedgeAllocator.update(w, r, c, q);
        _checkInvariants(c, q.floorBps, next, un);
    }

    function testFuzz_invariantsHoldOverEpochs(uint256 seed) public pure {
        (uint64[] memory w, int256[] memory r, uint64[] memory c, HedgeAllocator.Params memory q) = _randomInputs(seed);
        for (uint256 t; t < 10; ++t) {
            for (uint256 i; i < r.length; ++i) {
                r[i] = int256(uint256(keccak256(abi.encode(seed, t, i))) % 0.1e18) - 0.05e18;
            }
            uint64 un;
            (w, un) = HedgeAllocator.update(w, r, c, q);
            _checkInvariants(c, q.floorBps, w, un);
        }
    }

    /// @dev Raising a sleeve's own return never lowers its next weight (caps not binding). Index 0 also absorbs
    ///      rounding dust, so it is monotone up to < N wei.
    function testFuzz_monotoneInOwnReturn(uint256 seed, uint256 idx, int256 lo, int256 hi) public pure {
        (uint64[] memory w, int256[] memory r,, HedgeAllocator.Params memory q) = _randomInputs(seed);
        uint256 n = w.length;
        uint64[] memory c = _caps(n, NOCAP);
        idx = bound(idx, 0, n - 1);
        lo = bound(lo, -0.05e18, 0.05e18);
        hi = bound(hi, lo, 0.05e18);

        r[idx] = lo;
        (uint64[] memory a,) = HedgeAllocator.update(w, r, c, q);
        r[idx] = hi;
        (uint64[] memory b,) = HedgeAllocator.update(w, r, c, q);
        if (idx == 0) assertGe(uint256(b[0]) + n, a[0]);
        else assertGe(b[idx], a[idx]);
    }

    /// @dev Equal weights, higher return, no binding caps -> at least as much weight.
    function testFuzz_higherReturnWinsAtEqualWeight(uint256 seed, uint256 i, uint256 j) public pure {
        (uint64[] memory w, int256[] memory r,, HedgeAllocator.Params memory q) = _randomInputs(seed);
        uint256 n = w.length;
        vm.assume(n >= 2);
        i = bound(i, 0, n - 1);
        j = bound(j, 0, n - 2);
        if (j >= i) ++j;
        uint64 m = w[i] < w[j] ? w[i] : w[j];
        (w[i], w[j]) = (m, m);
        if (r[i] < r[j]) (r[i], r[j]) = (r[j], r[i]);
        (uint64[] memory next,) = HedgeAllocator.update(w, r, _caps(n, NOCAP), q);
        if (j == 0) assertGe(uint256(next[i]) + n, next[j]);
        else assertGe(next[i], next[j]);
    }

    // ------------------------------------------------------------------ multi-epoch simulation

    function _simulate(int256 rLeader, uint64 eta, uint256 epochs) internal returns (uint64[] memory w) {
        p.etaWad = eta;
        w = HedgeAllocator.initialWeights(4);
        int256[] memory r = _r4(0, rLeader, 0, 0);
        uint64[] memory c = _caps(4, NOCAP);
        for (uint256 t; t < epochs; ++t) {
            uint64 un;
            (w, un) = HedgeAllocator.update(w, r, c, p);
            assertEq(un, 0);
            assertGe(w[0], 0.0125e18, "passive keeps its floor");
        }
    }

    function test_sim_consistentWinnerConverges() public {
        // target 1 - gamma + gamma / N = 0.9625; the Hedge-plus-floor fixed point at eta = 3 is ~0.96056
        uint64[] memory w = _simulate(0.001e18, 3e18, 20);
        assertApproxEqAbs(w[1], 0.9625e18, 0.0025e18);
        assertApproxEqAbs(w[1], 0.96056e18, 0.0001e18);

        // eta = 0.2 converges to its own (lower) fixed point ~0.8067
        w = _simulate(0.001e18, 0.2e18, 200);
        assertApproxEqAbs(w[1], 0.80666e18, 0.0001e18);
        console2.log("eta=0.2 leader weight after 200 epochs", w[1]);
    }

    function test_sim_consistentWinnerHitsCap() public {
        p.etaWad = 1e18;
        uint64[] memory w = HedgeAllocator.initialWeights(4);
        uint64[] memory c = _caps(4, NOCAP);
        c[1] = 0.5e18;
        for (uint256 t; t < 30; ++t) {
            (w,) = HedgeAllocator.update(w, _r4(0, 0.002e18, 0, 0), c, p);
        }
        assertEq(w[1], 0.5e18);
        assertEq(_sum(w), WAD);
    }

    function test_sim_consistentLoserFallsToFloor() public {
        uint64[] memory w = _simulate(-0.001e18, 3e18, 20);
        // floor share 0.0125; fixed point at eta = 3 is ~0.013129
        assertApproxEqAbs(w[1], 0.0125e18, 0.001e18);
        assertGe(w[1], 0.0125e18);
        assertApproxEqAbs(w[1], 0.013129e18, 0.00001e18);
    }

    function test_passiveExpert_survivesRelentlessLosses() public {
        p.etaWad = type(uint64).max;
        p.floorBps = 1; // smallest floor
        uint64[] memory w = HedgeAllocator.initialWeights(8);
        int256[] memory r = _returns(8, 0.05e18);
        r[0] = -0.05e18;
        for (uint256 t; t < 50; ++t) {
            (w,) = HedgeAllocator.update(w, r, _caps(8, NOCAP), p);
            assertGt(w[0], 0);
        }
        assertGe(w[0], HedgeAllocator.floorShare(8, 1));
        assertApproxEqAbs(w[0], HedgeAllocator.floorShare(8, 1), 1e9);
    }

    // ------------------------------------------------------------------ gas

    function _gas(uint256 n) internal view returns (uint256 used) {
        uint64[] memory w = HedgeAllocator.initialWeights(n);
        int256[] memory r = new int256[](n);
        uint64[] memory c = _caps(n, NOCAP);
        for (uint256 i; i < n; ++i) {
            r[i] = int256(i * 0.0003e18) - 0.001e18;
        }
        c[n - 1] = 0.05e18; // one binding cap -> two water-fill passes
        uint256 g = gasleft();
        HedgeAllocator.update(w, r, c, p);
        used = g - gasleft();
    }

    function test_gas_update() public view {
        uint256 g4 = _gas(4);
        uint256 g8 = _gas(8);
        console2.log("HedgeAllocator.update gas, N=4:", g4);
        console2.log("HedgeAllocator.update gas, N=8:", g8);
        assertLt(g8, 60_000);
    }
}
