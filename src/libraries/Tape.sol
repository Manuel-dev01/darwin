// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";

/// @title Tape
/// @notice Per-pool price tape for the swap hot path: a ring buffer of at most one observation per block, giving a
///         time-weighted average tick (TWAP) and a realized volatility estimate, plus a one-slot boundary sentinel
///         that tells `afterSwap` whether the tick has left the band bracketed by the live sleeves' range bounds.
/// @dev Observation model. The hook calls `write` from `beforeSwap` with the pre-swap tick. Ticks only move inside
///      swap blocks and every swap block writes, so the tick written at t_k is the tick that held over the whole
///      interval (t_{k-1}, t_k]. Therefore:
///        - tickCumulative += tick * (t_k - t_{k-1})                     exact integral of the tick over time
///        - varCumulative  += (tick_k - tick_{k-1})^2                    realized variance in tick^2 units
///      The tick change tick_k - tick_{k-1} happened during block t_{k-1}, so varCumulative is a step function that
///      jumps just after t_{k-1}; tickCumulative is piecewise linear and is interpolated exactly.
///
///      Storage. `State.head` is one packed word holding a copy of the newest observation plus the ring cursor, so
///      `write` is one SLOAD on a no-op and SLOAD + 2 SSTOREs on a new block. `State.obs` is a fixed ring of
///      `CAPACITY` packed words. Word layout (bit offsets, LSB first):
///        [0, 32)    uint32  timestamp
///        [32, 56)   int24   tick              the tick written at `timestamp`
///        [56, 112)  int56   tickCumulative    wraps mod 2^56 like Uniswap v3; only differences are meaningful
///        [112, 224) uint112 varCumulative     wraps mod 2^112 (unreachable in practice: <= 3.2e12 per write)
///        [224, 240) uint16  index             head only: ring slot of the newest observation
///        [240, 256) uint16  cardinality       head only: number of valid observations, 1..CAPACITY
///
///      Coverage. CAPACITY = 1024 observations is 1024 swap blocks, e.g. at least 17 minutes on a 1 s chain with a
///      swap in every block, and far more on a quiet pool. A query older than the buffer is clamped to the oldest
///      observation and the shorter span actually covered is used (see `observe`, `twapTick`, `sigmaTicks`). Nothing
///      here reverts on a short buffer: callers decide whether the coverage (`oldestTimestamp`) is enough.
///      Timestamps are uint32 seconds; the library assumes `time >= newest timestamp` (block.timestamp) and is
///      valid until 2106.
library Tape {
    /// @notice Ring buffer size in observations (one storage slot each).
    uint256 internal constant CAPACITY = 1024;

    error AlreadyInitialized();

    /// @notice Decoded observation (memory view; storage keeps packed words).
    struct Observation {
        uint32 timestamp;
        int24 tick;
        int56 tickCumulative;
        uint112 varCumulative;
    }

    /// @notice Per-pool tape. The hook keeps one in a `mapping(PoolId => Tape.State)`.
    struct State {
        uint256 head;
        uint256[CAPACITY] obs;
    }

    /// @notice One-slot boundary sentinel read by `afterSwap`.
    /// @dev `lower` is the nearest live boundary <= the tick at compute time and `upper` the nearest boundary above
    ///      it. A tick in [lower, upper) has crossed nothing; `armed == false` silences the sentinel entirely.
    struct Sentinel {
        int24 lower;
        int24 upper;
        bool armed;
    }

    uint256 private constant MASK_OBS = (1 << 224) - 1;

    // ---------------------------------------------------------------- tape

    /// @notice Seeds the tape with the pool's initial tick. Call once, from `afterInitialize`.
    function initialize(State storage self, uint32 time, int24 tick) internal {
        if (self.head != 0) revert AlreadyInitialized();
        uint256 w = _pack(time, tick, 0, 0);
        self.obs[0] = w;
        self.head = w | (1 << 240); // index 0, cardinality 1
    }

    /// @notice Records the pre-swap tick for this block. Call from `beforeSwap`.
    /// @dev A second call with the same timestamp is a no-op costing a single SLOAD. Requires `initialize`.
    function write(State storage self, uint32 time, int24 tick) internal {
        uint256 head = self.head;
        if (uint32(head) == time) return;
        unchecked {
            int24 lastTick = int24(uint24(head >> 32));
            int56 tc = int56(uint56(head >> 56)) + int56(tick) * int56(uint56(time - uint32(head)));
            int256 d = int256(tick) - lastTick;
            uint112 vc = uint112(head >> 112) + uint112(uint256(d * d));

            uint256 index = uint16(head >> 224) + 1;
            if (index == CAPACITY) index = 0;
            uint256 cardinality = head >> 240;
            if (cardinality < CAPACITY) ++cardinality;

            uint256 w = _pack(time, tick, tc, vc);
            self.obs[index] = w;
            self.head = w | (index << 224) | (cardinality << 240);
        }
    }

    /// @notice Pre-pays the zero-to-nonzero SSTORE for ring slots [from, to) that have never held an observation,
    ///         so the first pass of swaps over them costs ~5k instead of ~22k gas. Optional; anyone may fund it.
    /// @dev Writes the placeholder word 1, which is never read: slots at or above `cardinality` are not valid.
    function prewarm(State storage self, uint256 from, uint256 to) internal {
        if (to > CAPACITY) to = CAPACITY;
        uint256 cardinality = self.head >> 240;
        if (from < cardinality) from = cardinality;
        for (uint256 i = from; i < to; ++i) {
            if (self.obs[i] == 0) self.obs[i] = 1;
        }
    }

    /// @notice Cumulative values at `time - secondsAgo`.
    /// @param time The current timestamp (block.timestamp).
    /// @param currentTick The live pool tick, used to extrapolate from the newest observation to `time`.
    /// @return tickCumulative Integral of the tick up to `timestamp` (mod 2^56).
    /// @return varCumulative Sum of squared tick changes that happened before `timestamp` (mod 2^112).
    /// @return timestamp The timestamp actually observed: `time - secondsAgo`, or the oldest observation's timestamp
    ///         if the buffer does not reach that far back.
    function observe(State storage self, uint32 time, uint32 secondsAgo, int24 currentTick)
        internal
        view
        returns (int56 tickCumulative, uint112 varCumulative, uint32 timestamp)
    {
        uint256 head = self.head;
        unchecked {
            uint32 target = secondsAgo < time ? time - secondsAgo : 0;
            uint32 lastTs = uint32(head);
            if (target >= lastTs) {
                tickCumulative = int56(uint56(head >> 56));
                varCumulative = uint112(head >> 112);
                if (target != lastTs) {
                    // virtual observation: currentTick has held since lastTs and its change happened in block lastTs
                    tickCumulative += int56(currentTick) * int56(uint56(target - lastTs));
                    int256 d = int256(currentTick) - int24(uint24(head >> 32));
                    varCumulative += uint112(uint256(d * d));
                }
                return (tickCumulative, varCumulative, target);
            }

            uint256 cardinality = head >> 240;
            uint256 l = (uint16(head >> 224) + 1) % cardinality; // oldest
            uint256 before = self.obs[l];
            if (target <= uint32(before)) {
                return (int56(uint56(before >> 56)), uint112(before >> 112), uint32(before));
            }

            // oldest.timestamp < target < newest.timestamp, so cardinality >= 2 and the search terminates
            uint256 atOrAfter;
            uint256 r = l + cardinality - 1;
            while (true) {
                uint256 i = (l + r) >> 1;
                before = self.obs[i % cardinality];
                if (uint32(before) <= target) {
                    atOrAfter = self.obs[(i + 1) % cardinality];
                    if (target <= uint32(atOrAfter)) break;
                    l = i + 1;
                } else {
                    r = i - 1;
                }
            }

            int56 tcBefore = int56(uint56(before >> 56));
            uint32 tsBefore = uint32(before);
            // both ends share one tick over the interval, so the division is exact
            tickCumulative = tcBefore + (int56(uint56(atOrAfter >> 56)) - tcBefore)
                / int56(uint56(uint32(atOrAfter) - tsBefore)) * int56(uint56(target - tsBefore));
            varCumulative = target == tsBefore ? uint112(before >> 112) : uint112(atOrAfter >> 112);
            timestamp = target;
        }
    }

    /// @notice Time-weighted average tick over the last `window` seconds, rounded toward negative infinity.
    /// @dev If the buffer is shorter than `window`, averages over the span it covers (oldest observation to `time`).
    ///      A zero span (window 0, or a tape that starts at `time`) returns `currentTick`. Never reverts.
    function twapTick(State storage self, uint32 time, uint32 window, int24 currentTick) internal view returns (int24) {
        (int56 tcNow,,) = observe(self, time, 0, currentTick);
        (int56 tcAgo,, uint32 ts) = observe(self, time, window, currentTick);
        unchecked {
            int56 span = int56(uint56(time - ts));
            if (span == 0) return currentTick;
            int56 delta = tcNow - tcAgo;
            int56 avg = delta / span;
            if (delta < 0 && delta % span != 0) --avg;
            return int24(avg);
        }
    }

    /// @notice Realized volatility over the last `window` seconds, in ticks.
    /// @dev sigma = sqrt(sum of (tick_k - tick_{k-1})^2 over tick changes in [time - window, time)), i.e. the
    ///      realized standard deviation of the tick move over a `window`-second horizon. One tick is ~1 bp of price,
    ///      so sigma is also roughly the window's volatility in bps. If the buffer covers a shorter span s < window,
    ///      the variance is scaled by window / s (sqrt-of-time rule). A zero span returns 0. Rounded down.
    ///      Per-sqrt-second volatility is sigmaTicks(window) / sqrt(window).
    function sigmaTicks(State storage self, uint32 time, uint32 window, int24 currentTick)
        internal
        view
        returns (uint256)
    {
        (, uint112 vcNow,) = observe(self, time, 0, currentTick);
        (, uint112 vcAgo, uint32 ts) = observe(self, time, window, currentTick);
        unchecked {
            uint256 span = time - ts;
            if (span == 0) return 0;
            return FixedPointMathLib.sqrt(uint256(uint112(vcNow - vcAgo)) * window / span);
        }
    }

    /// @notice Timestamp of the oldest observation still in the buffer (the earliest a query can reach).
    function oldestTimestamp(State storage self) internal view returns (uint32) {
        uint256 head = self.head;
        uint256 cardinality = head >> 240;
        if (cardinality == 0) return 0;
        return uint32(self.obs[(uint16(head >> 224) + 1) % cardinality]);
    }

    /// @notice The newest observation and the ring cursor.
    function latest(State storage self) internal view returns (Observation memory o, uint16 index, uint16 cardinality) {
        uint256 head = self.head;
        return (_unpack(head), uint16(head >> 224), uint16(head >> 240));
    }

    /// @notice The observation in ring slot `i` (only meaningful for `i < cardinality`).
    function observationAt(State storage self, uint256 i) internal view returns (Observation memory) {
        return _unpack(self.obs[i]);
    }

    // ---------------------------------------------------------------- sentinel

    /// @notice Hot path: whether `tick` has left [lower, upper). One SLOAD.
    /// @dev tick == upper counts as crossed (a position [l, u) is out of range at u); tick == lower does not.
    function crossed(Sentinel storage s, int24 tick) internal view returns (bool c) {
        assembly ("memory-safe") {
            let w := sload(s.slot)
            let lower := signextend(2, w)
            let upper := signextend(2, shr(24, w))
            let armed := and(shr(48, w), 0xff)
            c := and(iszero(iszero(armed)), or(slt(tick, lower), iszero(slt(tick, upper))))
        }
    }

    /// @notice Brackets `tick` by the nearest boundaries: `lower` = max{b <= tick} (type(int24).min if none),
    ///         `upper` = min{b > tick} (type(int24).max if none). Order and duplicates in `boundaries` don't matter.
    /// @dev Off the hot path: run after rebalances over every live sleeve's (and probe's) tickLower/tickUpper.
    ///      With no boundaries the bracket is (min, max), which no valid tick can cross.
    function compute(int24 tick, int24[] memory boundaries) internal pure returns (int24 lower, int24 upper) {
        lower = type(int24).min;
        upper = type(int24).max;
        for (uint256 i; i < boundaries.length; ++i) {
            int24 b = boundaries[i];
            if (b <= tick) {
                if (b > lower) lower = b;
            } else if (b < upper) {
                upper = b;
            }
        }
    }

    /// @notice Stores a bracket and arms the sentinel.
    function set(Sentinel storage s, int24 lower, int24 upper) internal {
        s.lower = lower;
        s.upper = upper;
        s.armed = true;
    }

    /// @notice `compute` + `set` in one call.
    function rearm(Sentinel storage s, int24 tick, int24[] memory boundaries) internal {
        (int24 lower, int24 upper) = compute(tick, boundaries);
        set(s, lower, upper);
    }

    /// @notice Silences the sentinel (e.g. after emitting, until the rebalance recomputes it).
    function disarm(Sentinel storage s) internal {
        s.armed = false;
    }

    // ---------------------------------------------------------------- packing

    function _pack(uint32 time, int24 tick, int56 tc, uint112 vc) private pure returns (uint256) {
        return uint256(time) | (uint256(uint24(tick)) << 32) | (uint256(uint56(tc)) << 56) | (uint256(vc) << 112);
    }

    function _unpack(uint256 w) private pure returns (Observation memory o) {
        w &= MASK_OBS;
        o.timestamp = uint32(w);
        o.tick = int24(uint24(w >> 32));
        o.tickCumulative = int56(uint56(w >> 56));
        o.varCumulative = uint112(w >> 112);
    }
}
