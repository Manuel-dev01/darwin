// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";

/// @title HedgeAllocator
/// @notice Multiplicative-weights (Hedge) capital allocator across curator sleeves, with an exploration floor and
///         per-sleeve capacity caps. Pure math, no storage.
/// @dev Deployed as an external linked library: `update` is `public`, so its bytecode lives in its own contract and
///      the hook reaches it through DELEGATECALL (keeps the hook under the 24,576-byte limit).
///
///      Every array is indexed by live sleeve; the caller passes only live sleeves. Index 0 is the passive full-range
///      sleeve, which is always an expert: it never drops to zero weight and it absorbs rounding dust.
///
///      One epoch, in order:
///        1. clip:      r~_i = clip(r_i / rho, -1, 1)
///        2. exp:       u_i  = w_i * e^(eta * r~_i)            (kept at WAD^2 scale, no rounding)
///        3. normalise: q_i  = u_i / sum(u)                     (uniform if every w_i is zero)
///        4. floor:     w'_i = (1 - gamma) * q_i + gamma / N    (every live sleeve gets at least gamma / N)
///        5. water-fill against caps c_i: next_i = min(c_i, w'_i * F / B), where F is the mass left after the capped
///           sleeves take their caps and B is the floor-mixed weight of the uncapped sleeves. Repeated until no new
///           sleeve binds (at most N + 1 passes). Each pass can only raise F / B, so a capped sleeve stays capped.
///        6. dust:      the rounding remainder goes to index 0 up to its cap; what index 0 cannot take, plus any
///           capacity shortfall (every sleeve at its cap with sum(c) < 1), is returned as `unallocated`.
///
///      Guarantees (for valid inputs):
///        - sum(next) + unallocated == 1e18 exactly
///        - next_i <= min(capsWad_i, 1e18)
///        - next_i >= min(gamma / N, c_i): a live sleeve only goes below the floor share when its cap is lower
///        - next_0 > 0 (floorBps > 0 and capsWad_0 > 0 are enforced)
///        - unallocated > 0 only when every sleeve sits at its cap, or as rounding dust (< N wei) that index 0 has
///          no cap room for
///
///      Regret: with rewards mapped to [0, 1] and eta = sqrt(8 ln N / T), Hedge guarantees
///      R_T <= sqrt(T ln N / 2) against the best sleeve in hindsight. Here rewards live in [-1, 1]; with
///      r' = (r~ + 1) / 2 in [0, 1], e^(eta' * r') is proportional to e^(eta' / 2 * r~) and Hedge ignores the
///      constant, so on this scale the tuned rate is eta = sqrt(8 ln N / T) / 2 = sqrt(2 ln N / T). The exploration
///      floor adds at most gamma * T to the regret.
///
///      Stationary point: with a fixed floor, a sleeve that always earns +rho does not reach 1 - gamma + gamma / N;
///      it settles where the exp step removes exactly what the floor re-injects into the others. For N = 4 and
///      gamma = 5% that is about 0.807 at eta = 0.2, 0.941 at eta = 1 and 0.961 at eta = 3.
library HedgeAllocator {
    using FixedPointMathLib for uint256;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant BPS = 10_000;
    /// @dev 1 bps expressed in WAD.
    uint256 internal constant BPS_TO_WAD = 1e14;
    uint256 internal constant MAX_SLEEVES = 8;

    error SleeveCount(uint256 n);
    error LengthMismatch();
    error InvalidParams();
    error WeightsExceedWad(uint256 sum);
    error ZeroPassiveCap();

    /// @param etaWad learning rate in WAD, e.g. 0.2e18
    /// @param rhoBps reward scale: an excess return of +rho bps in one epoch maps to the full reward of +1
    /// @param floorBps total exploration budget gamma, shared equally across live sleeves; in (0, 10_000]
    struct Params {
        uint64 etaWad;
        uint32 rhoBps;
        uint16 floorBps;
    }

    /// @notice Runs one Hedge epoch: clip, exp, normalise, floor mix, water-fill, dust.
    /// @param weights current weights in WAD (sum <= 1e18; index 0 = passive expert). A zero entry is a newly
    ///        promoted sleeve and starts at the floor share.
    /// @param returnsWad excess return r_i of each sleeve over its own HODL basket for the epoch, in WAD
    ///        (0.001e18 = +0.1%)
    /// @param capsWad max weight per sleeve in WAD (k x stake / NAV, computed by the caller); any value >= 1e18 is
    ///        uncapped. capsWad[0] must be > 0.
    /// @param p allocator parameters
    /// @return next new weights in WAD
    /// @return unallocated 1e18 - sum(next): the capacity-bound remainder that stays in the vault buffer
    function update(uint64[] memory weights, int256[] memory returnsWad, uint64[] memory capsWad, Params memory p)
        public
        pure
        returns (uint64[] memory next, uint64 unallocated)
    {
        uint256 n = weights.length;
        if (n == 0 || n > MAX_SLEEVES) revert SleeveCount(n);
        if (returnsWad.length != n || capsWad.length != n) revert LengthMismatch();
        if (p.rhoBps == 0 || p.floorBps == 0 || p.floorBps > BPS) revert InvalidParams();
        if (capsWad[0] == 0) revert ZeroPassiveCap();

        // 1-2. clip + exp. |eta * r~| <= 18.45e18, so each factor lies in [~1e10, ~1.03e26] and
        //      u_i <= 1e18 * 1.03e26; the sum over 8 sleeves stays far below 2^256.
        uint256[] memory w = new uint256[](n);
        uint256 sumW;
        uint256 sumU;
        for (uint256 i; i < n; ++i) {
            sumW += weights[i];
            int256 x = (int256(uint256(p.etaWad)) * scaledReward(returnsWad[i], p.rhoBps)) / int256(WAD);
            w[i] = uint256(weights[i]) * uint256(FixedPointMathLib.expWad(x));
            sumU += w[i];
        }
        if (sumW > WAD) revert WeightsExceedWad(sumW);

        // 3-4. normalise + floor mix. u_i * (1 - gamma) <= 1.03e62, so mulDiv never overflows.
        uint256 gamma = uint256(p.floorBps) * BPS_TO_WAD;
        uint256 share = gamma / n;
        uint256 b; // floor-mixed weight of the uncapped sleeves
        for (uint256 i; i < n; ++i) {
            uint256 q = sumU == 0 ? (WAD - gamma) / n : w[i].mulDiv(WAD - gamma, sumU);
            w[i] = q + share; // >= share > 0
            b += w[i];
        }

        // 5. water-fill. Starts at F = 1e18 >= B, so the first pass also renormalises the floor-mix dust.
        next = new uint64[](n);
        uint256 capped; // bitmask of sleeves pinned at their cap
        uint256 free = WAD; // mass left for the uncapped sleeves
        for (uint256 pass; pass <= n; ++pass) {
            bool changed;
            for (uint256 i; i < n; ++i) {
                if (capped & (1 << i) != 0) continue;
                uint256 c = _cap(capsWad[i]);
                uint256 x = w[i].mulDiv(free, b);
                if (x > c) {
                    capped |= 1 << i;
                    changed = true;
                    next[i] = uint64(c); // c <= 1e18 < 2^64
                } else {
                    next[i] = uint64(x); // x <= free <= 1e18
                }
            }
            if (!changed) break;
            // Every newly capped sleeve had c_i < x_i and sum(x) <= free, so free stays positive.
            free = WAD;
            b = 0;
            for (uint256 i; i < n; ++i) {
                if (capped & (1 << i) != 0) free -= _cap(capsWad[i]);
                else b += w[i];
            }
        }

        // 6. dust. sum(next) <= sum(capped caps) + free == 1e18.
        uint256 total;
        for (uint256 i; i < n; ++i) {
            total += next[i];
        }
        uint256 rem = WAD - total;
        uint256 room = _cap(capsWad[0]) - next[0];
        uint256 add = rem < room ? rem : room;
        next[0] += uint64(add);
        unallocated = uint64(rem - add);
    }

    /// @notice Scaled reward r~ = clip(r / rho, -1, 1) in WAD.
    /// @dev Saturates before dividing, so any int256 return is safe. Division truncates toward zero; the map is
    ///      monotone non-decreasing in `rWad`.
    function scaledReward(int256 rWad, uint32 rhoBps) internal pure returns (int256) {
        int256 rho = int256(uint256(rhoBps) * BPS_TO_WAD);
        if (rWad >= rho) return int256(WAD);
        if (rWad <= -rho) return -int256(WAD);
        return (rWad * int256(WAD)) / rho;
    }

    /// @notice Equal weights for `n` sleeves; the rounding dust goes to the passive expert at index 0.
    function initialWeights(uint256 n) internal pure returns (uint64[] memory w) {
        if (n == 0 || n > MAX_SLEEVES) revert SleeveCount(n);
        w = new uint64[](n);
        uint64 each = uint64(WAD / n);
        for (uint256 i; i < n; ++i) {
            w[i] = each;
        }
        w[0] += uint64(WAD - uint256(each) * n);
    }

    /// @notice The exploration floor each of `n` live sleeves is guaranteed (cap permitting): gamma / N in WAD.
    function floorShare(uint256 n, uint16 floorBps) internal pure returns (uint256) {
        return (uint256(floorBps) * BPS_TO_WAD) / n;
    }

    function _cap(uint64 c) private pure returns (uint256) {
        return c < WAD ? c : WAD;
    }
}
