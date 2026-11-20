// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {Tape} from "../../src/libraries/Tape.sol";

/// @dev Holds a tape and a sentinel in storage. Tape.head is slot 0, the ring is slots 1..1024, the sentinel 1025.
contract TapeHarness {
    Tape.State internal tape;
    Tape.Sentinel internal sentinel;

    function initialize(uint32 t, int24 tick) external {
        Tape.initialize(tape, t, tick);
    }

    function write(uint32 t, int24 tick) external {
        Tape.write(tape, t, tick);
    }

    function writeGas(uint32 t, int24 tick) external returns (uint256 g) {
        g = gasleft();
        Tape.write(tape, t, tick);
        g -= gasleft();
    }

    /// @dev The second write in one call: storage is warm regardless of how the test runner treats call boundaries.
    function writeGasWarm(uint32 t, int24 tick) external returns (uint256 g) {
        Tape.write(tape, t, tick);
        g = gasleft();
        Tape.write(tape, t, tick);
        g -= gasleft();
    }

    function prewarm(uint256 from, uint256 to) external {
        Tape.prewarm(tape, from, to);
    }

    function observe(uint32 t, uint32 ago, int24 tick) external view returns (int56, uint112, uint32) {
        return Tape.observe(tape, t, ago, tick);
    }

    function twap(uint32 t, uint32 window, int24 tick) external view returns (int24) {
        return Tape.twapTick(tape, t, window, tick);
    }

    function sigma(uint32 t, uint32 window, int24 tick) external view returns (uint256) {
        return Tape.sigmaTicks(tape, t, window, tick);
    }

    function oldest() external view returns (uint32) {
        return Tape.oldestTimestamp(tape);
    }

    function latest() external view returns (Tape.Observation memory, uint16, uint16) {
        return Tape.latest(tape);
    }

    function at(uint256 i) external view returns (Tape.Observation memory) {
        return Tape.observationAt(tape, i);
    }

    function set(int24 lower, int24 upper) external {
        Tape.set(sentinel, lower, upper);
    }

    function rearm(int24 tick, int24[] memory b) external {
        Tape.rearm(sentinel, tick, b);
    }

    function disarm() external {
        Tape.disarm(sentinel);
    }

    function crossed(int24 tick) external view returns (bool) {
        return Tape.crossed(sentinel, tick);
    }

    function crossedGas(int24 tick) external view returns (bool c, uint256 g) {
        g = gasleft();
        c = Tape.crossed(sentinel, tick);
        g -= gasleft();
    }

    /// @dev The second check in one call (warm slot).
    function crossedGasWarm(int24 tick) external view returns (bool c, uint256 g) {
        Tape.crossed(sentinel, tick);
        g = gasleft();
        c = Tape.crossed(sentinel, tick);
        g -= gasleft();
    }

    function bounds() external view returns (int24, int24, bool) {
        return (sentinel.lower, sentinel.upper, sentinel.armed);
    }

    function compute(int24 tick, int24[] memory b) external pure returns (int24, int24) {
        return Tape.compute(tick, b);
    }
}

contract TapeTest is Test {
    TapeHarness h;

    uint32 constant T0 = 1_700_000_000;
    uint256 constant CAP = Tape.CAPACITY;

    // reference model: every effective write (strictly increasing timestamps), starting with initialize
    uint32[] refTs;
    int24[] refTick;

    function setUp() public {
        h = new TapeHarness();
    }

    // ---------------------------------------------------------------- helpers

    function _init(uint32 t, int24 tick) internal {
        h.initialize(t, tick);
        delete refTs;
        delete refTick;
        refTs.push(t);
        refTick.push(tick);
    }

    function _write(uint32 t, int24 tick) internal {
        h.write(t, tick);
        if (t != refTs[refTs.length - 1]) {
            refTs.push(t);
            refTick.push(tick);
        }
    }

    /// @dev Exact integral of the tick over (refTs[0], target]; segment (t_{k-1}, t_k] carries tick_k and
    ///      (t_last, now] carries `cur`.
    function _refTickCum(uint32 target, int24 cur) internal view returns (int256 cum) {
        uint256 n = refTs.length;
        for (uint256 k = 1; k < n; ++k) {
            if (target <= refTs[k - 1]) return cum;
            uint32 end = target < refTs[k] ? target : refTs[k];
            cum += int256(refTick[k]) * int256(uint256(end - refTs[k - 1]));
        }
        if (target > refTs[n - 1]) cum += int256(cur) * int256(uint256(target - refTs[n - 1]));
    }

    /// @dev Sum of squared tick changes whose block (t_{k-1}) is strictly before `target`.
    function _refVarCum(uint32 target, int24 cur) internal view returns (uint256 v) {
        uint256 n = refTs.length;
        for (uint256 k = 1; k < n; ++k) {
            if (refTs[k - 1] >= target) return v;
            int256 d = int256(refTick[k]) - refTick[k - 1];
            v += uint256(d * d);
        }
        if (refTs[n - 1] < target) {
            int256 d = int256(cur) - refTick[n - 1];
            v += uint256(d * d);
        }
    }

    function _floorDiv(int256 a, int256 b) internal pure returns (int256 q) {
        q = a / b;
        if (a < 0 && a % b != 0) q--;
    }

    function _refTwap(uint32 time, uint32 window, int24 cur, uint32 oldestTs) internal view returns (int24) {
        uint32 target = window < time ? time - window : 0;
        if (target < oldestTs) target = oldestTs;
        if (time == target) return cur;
        int256 d = _refTickCum(time, cur) - _refTickCum(target, cur);
        return int24(_floorDiv(d, int256(uint256(time - target))));
    }

    function _alternate(int24 d, uint256 n, uint32 dt) internal returns (uint32 t) {
        // init at -d, then +d, -d, ... so every tick change is 2d
        t = T0;
        _init(t, -d);
        for (uint256 k = 1; k <= n; ++k) {
            t += dt;
            _write(t, k % 2 == 1 ? d : -d);
        }
    }

    // ---------------------------------------------------------------- initialize / write

    function test_initialize_seedsHeadAndSlot0() public {
        _init(T0, -42);
        (Tape.Observation memory o, uint16 index, uint16 card) = h.latest();
        assertEq(o.timestamp, T0);
        assertEq(o.tick, -42);
        assertEq(o.tickCumulative, 0);
        assertEq(o.varCumulative, 0);
        assertEq(index, 0);
        assertEq(card, 1);
        assertEq(h.at(0).timestamp, T0);
        assertEq(h.oldest(), T0);
    }

    function test_initialize_revertsTwice() public {
        _init(T0, 0);
        vm.expectRevert(Tape.AlreadyInitialized.selector);
        h.initialize(T0 + 1, 0);
    }

    function test_write_sameTimestampIsNoop() public {
        _init(T0, 10);
        h.write(T0, 99); // same block as initialize
        (, uint16 index, uint16 card) = h.latest();
        assertEq(card, 1);
        _write(T0 + 12, 20);
        bytes32 head = vm.load(address(h), bytes32(uint256(0)));
        bytes32 slot2 = vm.load(address(h), bytes32(uint256(2)));
        bytes32 slot3 = vm.load(address(h), bytes32(uint256(3)));

        vm.record();
        h.write(T0 + 12, -500); // same block, different tick
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(h));
        assertEq(reads.length, 1, "one SLOAD");
        assertEq(writes.length, 0, "no SSTORE");

        assertEq(vm.load(address(h), bytes32(uint256(0))), head);
        assertEq(vm.load(address(h), bytes32(uint256(2))), slot2);
        assertEq(vm.load(address(h), bytes32(uint256(3))), slot3);
        (, index, card) = h.latest();
        assertEq(index, 1);
        assertEq(card, 2);
    }

    function test_write_accumulatesExactly() public {
        _init(T0, 100);
        _write(T0 + 10, 130); // held over (T0, T0+10]
        _write(T0 + 25, 90);
        (Tape.Observation memory o, uint16 index, uint16 card) = h.latest();
        assertEq(o.tick, 90);
        assertEq(o.tickCumulative, 130 * 10 + 90 * 15);
        assertEq(o.varCumulative, 30 * 30 + 40 * 40);
        assertEq(index, 2);
        assertEq(card, 3);
        // ring copy equals the head copy
        Tape.Observation memory r = h.at(2);
        assertEq(r.timestamp, o.timestamp);
        assertEq(r.tickCumulative, o.tickCumulative);
        assertEq(r.varCumulative, o.varCumulative);
    }

    // ---------------------------------------------------------------- TWAP

    function test_twap_constantTick() public {
        _init(T0, -1234);
        for (uint32 i = 1; i <= 20; ++i) {
            _write(T0 + i * 7, -1234);
        }
        uint32 nowTs = T0 + 200;
        assertEq(h.twap(nowTs, 60, -1234), -1234);
        assertEq(h.twap(nowTs, 140, -1234), -1234);
        assertEq(h.twap(nowTs, 5000, -1234), -1234); // clamped to oldest
    }

    function test_twap_stepChangeIsTimeWeighted() public {
        _init(T0, 100);
        _write(T0 + 30, 200); // 200 held over (T0, T0+30]
        uint32 nowTs = T0 + 60; // 50 held over (T0+30, T0+60]
        assertEq(h.twap(nowTs, 60, 50), (200 * 30 + 50 * 30) / 60); // 125
        assertEq(h.twap(nowTs, 45, 50), (200 * 15 + 50 * 30) / 45); // 100
        assertEq(h.twap(nowTs, 30, 50), 50);
        assertEq(h.twap(nowTs, 0, 50), 50); // zero window: spot
    }

    function test_twap_negativeRoundsTowardNegativeInfinity() public {
        _init(T0, 0);
        _write(T0 + 1, -3);
        assertEq(h.twap(T0 + 2, 2, 0), -2); // -1.5 -> -2
        assertEq(h.twap(T0 + 3, 3, 0), -1); // -1 exactly

        TapeHarness h2 = new TapeHarness();
        h2.initialize(T0, 0);
        h2.write(T0 + 1, 3);
        assertEq(h2.twap(T0 + 2, 2, 0), 1); // +1.5 -> 1
    }

    function test_twap_extremeTicks() public {
        _init(T0, TickMath.MIN_TICK);
        _write(T0 + 1000, TickMath.MAX_TICK);
        assertEq(h.twap(T0 + 1000, 1000, TickMath.MAX_TICK), TickMath.MAX_TICK);
        assertEq(h.twap(T0 + 2000, 2000, TickMath.MIN_TICK), 0);
    }

    function test_twap_youngTapeUsesOldestAvailable() public {
        _init(T0, 10);
        _write(T0 + 100, 30);
        // window 1800 > 300 covered seconds: average over (T0, T0+300]
        int24 expected = int24((30 * 100 + 60 * 200) / int256(300));
        assertEq(h.twap(T0 + 300, 1800, 60), expected);
        (int56 tc,, uint32 ts) = h.observe(T0 + 300, 1800, 60);
        assertEq(ts, T0);
        assertEq(tc, 0);
        // secondsAgo larger than the timestamp itself
        (,, ts) = h.observe(T0 + 300, type(uint32).max, 60);
        assertEq(ts, T0);
        // a tape that starts now has zero span
        TapeHarness h2 = new TapeHarness();
        h2.initialize(T0, 77);
        assertEq(h2.twap(T0, 1800, 99), 99);
        assertEq(h2.sigma(T0, 1800, 99), 0);
    }

    // ---------------------------------------------------------------- observe

    function test_observe_interpolatesBetweenObservations() public {
        _init(T0, 0);
        _write(T0 + 10, 100);
        _write(T0 + 30, -50);
        _write(T0 + 40, 7);
        uint32 nowTs = T0 + 40;
        // target T0+20 sits inside (T0+10, T0+30] where -50 held
        (int56 tc, uint112 vc, uint32 ts) = h.observe(nowTs, 20, 7);
        assertEq(ts, T0 + 20);
        assertEq(tc, 100 * 10 - 50 * 10);
        // var jumps happened at T0 (0->100) and T0+10 (100->-50): both before T0+20
        assertEq(vc, 100 * 100 + 150 * 150);
        // exact hit on an observation: the change made in that block is not yet counted
        (tc, vc, ts) = h.observe(nowTs, 30, 7);
        assertEq(ts, T0 + 10);
        assertEq(tc, 1000);
        assertEq(vc, 100 * 100);
    }

    function test_observe_extrapolatesFromLatest() public {
        _init(T0, 10);
        _write(T0 + 5, 20);
        (int56 tc, uint112 vc, uint32 ts) = h.observe(T0 + 50, 0, 35);
        assertEq(ts, T0 + 50);
        assertEq(tc, 20 * 5 + 35 * 45);
        assertEq(vc, 10 * 10 + 15 * 15);
        // same as what a write at that time would store
        _write(T0 + 50, 35);
        (Tape.Observation memory o,,) = h.latest();
        assertEq(o.tickCumulative, tc);
        assertEq(o.varCumulative, vc);
        // and between the latest and now
        (tc,, ts) = h.observe(T0 + 80, 20, -1);
        assertEq(ts, T0 + 60);
        assertEq(tc, 20 * 5 + 35 * 45 - 10);
    }

    function testFuzz_observeMatchesReference(uint256 seed, uint8 n, uint32 extra, uint32 ago, int24 cur) public {
        n = uint8(bound(n, 0, 40));
        cur = int24(bound(cur, TickMath.MIN_TICK, TickMath.MAX_TICK));
        uint32 t = T0;
        _init(t, int24(bound(int256(uint256(keccak256(abi.encode(seed, "t0")))), TickMath.MIN_TICK, TickMath.MAX_TICK)));
        for (uint256 k = 0; k < n; ++k) {
            uint256 r = uint256(keccak256(abi.encode(seed, k)));
            t += uint32(r % 50); // includes same-timestamp (no-op) writes
            _write(t, int24(int256(bound(r >> 64, 0, 2 * 887272)) - 887272));
        }
        uint32 nowTs = t + uint32(bound(extra, 0, 600));
        ago = uint32(bound(ago, 0, nowTs - T0 + 100));

        (int56 tc, uint112 vc, uint32 ts) = h.observe(nowTs, ago, cur);
        uint32 target = nowTs - ago < T0 ? T0 : nowTs - ago;
        assertEq(ts, target);
        assertEq(int256(tc), _refTickCum(target, cur));
        assertEq(uint256(vc), _refVarCum(target, cur));
        assertEq(h.twap(nowTs, ago, cur), _refTwap(nowTs, ago, cur, T0));
    }

    // ---------------------------------------------------------------- ring buffer

    function test_wraparound_keepsLastCapacityObservations() public {
        _init(T0, 0);
        uint32 t = T0;
        uint256 n = CAP + 77;
        for (uint256 k = 1; k <= n; ++k) {
            t += uint32(1 + (k % 5));
            _write(t, int24(int256((k * 7919) % 2001)) - 1000);
        }
        (Tape.Observation memory o, uint16 index, uint16 card) = h.latest();
        assertEq(card, CAP);
        assertEq(index, n % CAP);
        assertEq(o.timestamp, t);
        // oldest kept is write number n - CAP + 1
        uint32 oldestTs = refTs[n - CAP + 1];
        assertEq(h.oldest(), oldestTs);

        int24 cur = 333;
        uint32 nowTs = t + 9;
        uint32[6] memory windows = [uint32(1), 13, 600, nowTs - oldestTs - 1, nowTs - oldestTs, nowTs - oldestTs + 1];
        for (uint256 i; i < windows.length; ++i) {
            assertEq(h.twap(nowTs, windows[i], cur), _refTwap(nowTs, windows[i], cur, oldestTs), "twap");
        }
        // windows inside the buffer: cumulative differences match the full-history reference
        for (uint32 ago = 0; ago < nowTs - oldestTs; ago += 331) {
            (int56 tc, uint112 vc,) = h.observe(nowTs, ago, cur);
            (int56 tcO, uint112 vcO,) = h.observe(nowTs, nowTs - oldestTs, cur);
            assertEq(int256(tc - tcO), _refTickCum(nowTs - ago, cur) - _refTickCum(oldestTs, cur));
            assertEq(uint256(vc - vcO), _refVarCum(nowTs - ago, cur) - _refVarCum(oldestTs, cur));
        }
        // window older than the buffer clamps to the oldest observation
        (,, uint32 ts) = h.observe(nowTs, nowTs - T0, cur);
        assertEq(ts, oldestTs);

        // off-hot-path read cost on a full buffer (binary search over 1024 cold slots)
        vm.cool(address(h));
        uint256 g = gasleft();
        h.twap(nowTs, 1800, cur);
        console2.log("twapTick, full buffer (cold):", g - gasleft());
        vm.cool(address(h));
        g = gasleft();
        h.sigma(nowTs, 1800, cur);
        console2.log("sigmaTicks, full buffer (cold):", g - gasleft());
    }

    function test_prewarm_doesNotCreateObservations() public {
        _init(T0, 5);
        h.prewarm(0, CAP + 10);
        (, uint16 index, uint16 card) = h.latest();
        assertEq(card, 1);
        assertEq(index, 0);
        assertEq(h.at(0).timestamp, T0); // valid slot untouched
        assertEq(vm.load(address(h), bytes32(uint256(1 + 1))), bytes32(uint256(1)));
        _write(T0 + 10, 15);
        _write(T0 + 20, 25);
        assertEq(h.twap(T0 + 20, 20, 25), 20);
        assertEq(h.oldest(), T0);
    }

    // ---------------------------------------------------------------- sigma

    function test_sigma_constantTickIsZero() public {
        _init(T0, 4000);
        for (uint32 i = 1; i <= 30; ++i) {
            _write(T0 + i * 12, 4000);
        }
        assertEq(h.sigma(T0 + 400, 300, 4000), 0);
        assertEq(h.sigma(T0 + 400, 10_000, 4000), 0);
    }

    /// @dev Alternating ±d every 12 s: each change is 2d, so over a window holding n changes
    ///      sigma = sqrt(n * (2d)^2) = 2d * sqrt(n).
    function test_sigma_alternatingMatchesFormula() public {
        int24 d = 37;
        uint32 t = _alternate(d, 40, 12);
        // at the last write's timestamp with no pending move: window 192 s = 16 changes -> 8d
        assertEq(h.sigma(t, 16 * 12, d * (40 % 2 == 1 ? int24(1) : -1)), uint256(int256(8 * d)));
        // 12 s later, the pending move (-d -> +d) counts; window still 16 changes
        assertEq(h.sigma(t + 12, 16 * 12, d), uint256(int256(8 * d)));
        // 4 changes -> 4d
        assertEq(h.sigma(t, 4 * 12, -d), uint256(int256(4 * d)));
    }

    function test_sigma_shortBufferScalesBySqrtTime() public {
        int24 d = 50;
        uint32 t = _alternate(d, 4, 12); // covers 48 s with 4 changes of 2d
        // window 192 = 4x the covered span: variance 16d^2 * 4 = 64 d^2 -> 8d
        assertEq(h.sigma(t, 192, -d), uint256(int256(8 * d)));
    }

    function testFuzz_sigmaAlternating(int24 d, uint8 nChanges) public {
        d = int24(bound(d, 1, 400_000));
        uint256 n = bound(nChanges, 1, 60);
        uint32 t = _alternate(d, 64, 12);
        int24 lastTick = d * (64 % 2 == 1 ? int24(1) : -1);
        uint256 s = h.sigma(t, uint32(n * 12), lastTick);
        uint256 dd = uint256(int256(d));
        assertEq(s, _sqrt(4 * dd * dd * n), "floor(sqrt(n * (2d)^2))");
        assertApproxEqAbs(s, 2 * dd * _sqrt(n * 1e12) / 1e6, dd / 1e5 + 2, "~ 2d * sqrt(n)");
    }

    function _sqrt(uint256 x) internal pure returns (uint256 z) {
        if (x == 0) return 0;
        z = x;
        uint256 y = (x + 1) / 2;
        while (y < z) {
            z = y;
            y = (x / y + y) / 2;
        }
    }

    // ---------------------------------------------------------------- sentinel

    function test_compute_unsortedWithDuplicates() public view {
        int24[] memory b = new int24[](8);
        (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]) = (600, -1200, 60, 600, -60, 1200, -60, 60);
        (int24 lo, int24 up) = h.compute(0, b);
        assertEq(lo, -60);
        assertEq(up, 60);
        (lo, up) = h.compute(700, b);
        assertEq(lo, 600);
        assertEq(up, 1200);
        (lo, up) = h.compute(-5000, b);
        assertEq(lo, type(int24).min);
        assertEq(up, -1200);
        (lo, up) = h.compute(5000, b);
        assertEq(lo, 1200);
        assertEq(up, type(int24).max);
    }

    function test_compute_tickOnBoundaryIsLower() public view {
        int24[] memory b = new int24[](3);
        (b[0], b[1], b[2]) = (-60, 60, 120);
        (int24 lo, int24 up) = h.compute(60, b);
        assertEq(lo, 60);
        assertEq(up, 120);
    }

    function test_noBoundaries_neverCrossed() public {
        int24[] memory b = new int24[](0);
        (int24 lo, int24 up) = h.compute(123, b);
        assertEq(lo, type(int24).min);
        assertEq(up, type(int24).max);
        h.rearm(123, b);
        assertFalse(h.crossed(TickMath.MIN_TICK));
        assertFalse(h.crossed(TickMath.MAX_TICK));
        assertFalse(h.crossed(0));
    }

    function test_crossed_edges() public {
        int24[] memory b = new int24[](4);
        (b[0], b[1], b[2], b[3]) = (-600, 600, -120, 180);
        h.rearm(10, b);
        (int24 lo, int24 up, bool armed) = h.bounds();
        assertEq(lo, -120);
        assertEq(up, 180);
        assertTrue(armed);
        assertFalse(h.crossed(-120)); // tick == lower: still in range
        assertTrue(h.crossed(-121));
        assertFalse(h.crossed(179));
        assertTrue(h.crossed(180)); // tick == upper: crossed
        assertTrue(h.crossed(TickMath.MAX_TICK));
        assertTrue(h.crossed(TickMath.MIN_TICK));
    }

    function test_crossed_disarmedIsSilent() public {
        h.set(-60, 60);
        assertTrue(h.crossed(60));
        h.disarm();
        assertFalse(h.crossed(60));
        assertFalse(h.crossed(-61));
        (int24 lo, int24 up,) = h.bounds();
        assertEq(lo, -60);
        assertEq(up, 60);
        // never-set sentinel is disarmed
        TapeHarness h2 = new TapeHarness();
        assertFalse(h2.crossed(TickMath.MIN_TICK));
    }

    function testFuzz_computeBracketsTick(int24 tick, int24[12] memory raw, uint8 len) public {
        tick = int24(bound(tick, TickMath.MIN_TICK, TickMath.MAX_TICK));
        uint256 n = bound(len, 0, 12);
        int24[] memory b = new int24[](n);
        for (uint256 i; i < n; ++i) {
            b[i] = int24(bound(raw[i], TickMath.MIN_TICK, TickMath.MAX_TICK));
        }
        (int24 lo, int24 up) = h.compute(tick, b);
        assertLe(lo, tick);
        assertGt(up, tick);
        for (uint256 i; i < n; ++i) {
            // no boundary lies strictly inside the bracket, and every bracket end is a boundary or a sentinel value
            assertTrue(b[i] <= lo || b[i] >= up);
        }
        h.rearm(tick, b);
        assertFalse(h.crossed(tick));
        assertEq(h.crossed(lo), false);
        if (lo != type(int24).min) assertTrue(h.crossed(lo - 1));
        if (up != type(int24).max) assertTrue(h.crossed(up));
    }

    // ---------------------------------------------------------------- gas

    function test_gas_hotPath() public {
        _init(T0, 0);
        _write(T0 + 1, 10);

        // fresh ring slot (zero -> nonzero), cold storage as at the start of a swap tx
        vm.cool(address(h));
        uint256 gFresh = h.writeGas(T0 + 2, 20);

        // prewarmed ring slot (nonzero -> nonzero), cold: the steady state after the first lap
        h.prewarm(0, 8);
        vm.cool(address(h));
        uint256 gCold = h.writeGas(T0 + 3, 30);

        // same-timestamp no-op, cold and warm
        vm.cool(address(h));
        uint256 gNoopCold = h.writeGas(T0 + 3, 40);
        uint256 gNoopWarm = h.writeGasWarm(T0 + 3, 40);

        // sentinel check, cold and warm
        h.set(-600, 600);
        vm.cool(address(h));
        (bool c, uint256 gCrossCold) = h.crossedGas(700);
        assertTrue(c);
        (, uint256 gCrossWarm) = h.crossedGasWarm(0);

        console2.log("write, new block, fresh slot (cold):", gFresh);
        console2.log("write, new block, warm ring slot (cold):", gCold);
        console2.log("write, same block no-op (cold):", gNoopCold);
        console2.log("write, same block no-op (warm):", gNoopWarm);
        console2.log("sentinel crossed (cold):", gCrossCold);
        console2.log("sentinel crossed (warm):", gCrossWarm);

        assertLt(gFresh, 28_500);
        assertLt(gCold, 10_600);
        assertLt(gNoopCold, 2_400);
        assertLt(gCrossCold, 2_400);
        assertLt(gNoopWarm, 500);
        assertLt(gCrossWarm, 500);
    }
}
