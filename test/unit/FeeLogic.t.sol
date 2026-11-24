// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {FeeLogic} from "../../src/libraries/FeeLogic.sol";
import {PoolState, Sleeve, ExitClaim} from "../../src/types/DarwinTypes.sol";

/// @notice Performance fee, escrow, clawback, departure and fee vote in isolation. Share price is ~1 (supply == nav),
///         so a fee of x value mints ~x shares.
contract FeeLogicTest is Test {
    PoolState internal ps;
    Sleeve internal s;
    mapping(address => ExitClaim) internal exits;
    mapping(uint8 => Sleeve) internal voters;
    PoolId internal constant ID = PoolId.wrap(bytes32(uint256(1)));
    uint256 internal constant NAV = 10_000e18;

    function setUp() public {
        ps.totalShares = NAV;
        s.perfFeeBps = 1000; // 10%
        s.curator = address(0xC0);
    }

    function _epoch(uint256 v0, uint256 v1, uint256 h1) internal returns (uint256 minted, uint256 burned) {
        s.startValue = uint128(v0);
        return FeeLogic.settle(ps, s, ID, 1, v1, h1, NAV);
    }

    /// What `shares` redeem for: withdrawals pay nav x shares / (supply + virtual shares).
    function _worth(uint256 shares, uint256 supplyBefore) internal pure returns (uint256) {
        return shares * (NAV + 1) / (supplyBefore + 1e6);
    }

    function test_feeOnAlphaOnly() public {
        (uint256 m,) = _epoch(100e18, 110e18, 104e18); // up 10, but 4 of it is HODL
        assertApproxEqAbs(m, 0.6e18, 1e7, "10% of the 6 above HODL");
        assertLe(_worth(m, NAV), 0.6e18, "rounds for the vault");
        assertEq(s.escrowUnvested, m);
        assertEq(ps.totalShares, NAV + m);
    }

    function test_noFeeWithoutAlpha() public {
        (uint256 m,) = _epoch(100e18, 110e18, 112e18); // rose, but trailed HODL
        assertEq(m, 0);
    }

    function test_noFeeBelowHighWaterMark() public {
        _epoch(100e18, 90e18, 85e18); // beat HODL in a falling market, but below the mark: no fee
        assertEq(s.escrowUnvested, 0);
        _epoch(90e18, 98e18, 88e18); // recovering, still below 100
        assertEq(s.escrowUnvested, 0);
        (uint256 m,) = _epoch(98e18, 110e18, 97e18); // a new high: only the part above 100 pays
        assertApproxEqAbs(m, 1e18, 1e9);
        assertLe(_worth(m, NAV), 1e18);
    }

    /// Reallocation moving capital in or out is not performance: it must neither create a fee nor hide one.
    function test_capitalFlowsDoNotMoveTheMark() public {
        _epoch(100e18, 110e18, 100e18); // unit 1.1, mark 1.1
        (uint256 m,) = _epoch(1100e18, 1100e18, 1100e18); // 10x more capital, no return
        assertEq(m, 0, "an inflow was charged as profit");
        (m,) = _epoch(10e18, 11e18, 10e18); // almost all capital removed; 10% on what is left is a new high
        assertApproxEqRel(m, 0.1e18, 0.001e18, "an outflow hid real profit"); // supply grew 1e-4 since
    }

    /// One fee vests in exactly 24 equal epochs, all of it, and not a wei more.
    function test_singleFeeVestsLinearlyOver24Epochs() public {
        (uint256 m,) = _epoch(100e18, 110e18, 100e18);
        for (uint256 e = 1; e <= 24; ++e) {
            _epoch(0, 0, 0); // no capital: vesting only
            assertApproxEqAbs(s.escrowVested, m * e / 24, 24);
        }
        assertEq(s.escrowVested, m);
        assertEq(s.escrowUnvested, 0);
        assertEq(s.vestLeft, 0);
    }

    function test_clawbackBurnsUnvestedPortionOfLoss() public {
        (uint256 m,) = _epoch(100e18, 110e18, 100e18); // 1 share unit escrowed
        uint256 supply = ps.totalShares;
        (, uint256 burned) = _epoch(100e18, 96e18, 100e18); // 4 below HODL: claw back 0.4
        assertApproxEqRel(burned, 0.4e18, 0.001e18);
        assertEq(ps.totalShares, supply - burned);
        assertEq(uint256(s.escrowUnvested) + s.escrowVested, m - burned);
    }

    /// The loss is taken before the epoch's vesting step, and never reaches what had already vested.
    function test_clawbackCapsAtUnvestedAndSparesVested() public {
        (uint256 m,) = _epoch(100e18, 110e18, 100e18);
        for (uint256 e; e < 12; ++e) {
            _epoch(0, 0, 0);
        }
        uint256 vested = s.escrowVested;
        (, uint256 burned) = _epoch(100e18, 20e18, 100e18); // catastrophic
        assertEq(burned, m - vested, "everything unvested");
        assertEq(s.escrowUnvested, 0);
        assertEq(s.escrowVested, vested);
    }

    function test_laterFeeBlendsVestingTime() public {
        (uint256 m1,) = _epoch(100e18, 110e18, 100e18);
        for (uint256 e; e < 11; ++e) {
            _epoch(0, 0, 0);
        }
        (uint256 m2,) = _epoch(100e18, 110e18, 100e18); // 12th step, then a second fee
        assertGt(m2, 0);
        // unvested m1/2 with 12 left, plus m2 with 24 left
        assertGe(s.vestLeft, 20); // 20 epochs, rounded up
        assertLe(s.vestLeft, 21);
        assertApproxEqAbs(uint256(s.escrowUnvested) + s.escrowVested, m1 + m2, 1);
    }

    function test_departureForfeitsUnvestedAndTimelocksTheRest() public {
        s.stakeShares = 5e18;
        (uint256 m,) = _epoch(100e18, 110e18, 100e18);
        _epoch(0, 0, 0);
        uint256 vested = s.escrowVested;
        uint256 burned = FeeLogic.depart(ps, s, exits, ID, 1);
        assertEq(burned, m - vested);
        assertEq(exits[address(0xC0)].shares, 5e18 + vested);
        assertEq(exits[address(0xC0)].unlockAt, block.timestamp + 7 days);
        assertEq(uint256(s.stakeShares) + s.escrowVested + s.escrowUnvested, 0);
        assertEq(ps.totalShares, NAV + m - burned);
    }

    /// Any epoch sequence: supply moves by exactly minted - burned, escrow never loses or creates shares, the fee is
    /// never worth more than bps x alpha, and the vesting clock stays in range.
    function testFuzz_escrowAccounting(uint256 seed) public {
        uint256 expected;
        for (uint256 e; e < 40; ++e) {
            uint256 r = uint256(keccak256(abi.encode(seed, e)));
            uint256 v0 = (r & 0xffffffffff) % 3 == 0 ? (r >> 8) % 1000 : 1e18 + (r >> 8) % 1000e18; // dust or large
            uint256 v1 = v0 * (50 + (r >> 80) % 101) / 100;
            uint256 h1 = v0 * (50 + (r >> 96) % 101) / 100;
            uint256 supply = ps.totalShares;
            (uint256 m, uint256 b) = _epoch(v0, v1, h1);
            assertEq(ps.totalShares, supply + m - b, "supply");
            expected = expected + m - b;
            assertEq(uint256(s.escrowUnvested) + s.escrowVested, expected, "escrow conservation");
            if (v1 <= h1) assertEq(m, 0, "fee without alpha");
            else assertLe(m * NAV / (supply + 1e6), (v1 - h1) / 10 + 1, "fee above bps x alpha");
            assertLe(s.vestLeft, 24);
            if (s.escrowUnvested > 0) assertGt(s.vestLeft, 0, "unvested shares with no clock");
        }
    }

    /*//////////////////////////////////////////////////////////////
                                FEE VOTE
    //////////////////////////////////////////////////////////////*/

    function _vote(uint24[3] memory f, uint64[3] memory w) internal returns (uint24) {
        uint8[] memory ids = new uint8[](3);
        uint64[] memory weights = new uint64[](3);
        for (uint8 i; i < 3; ++i) {
            ids[i] = i;
            weights[i] = w[i];
            voters[i].feeVote = f[i];
        }
        return FeeLogic.medianFee(voters, ids, weights, 3000, 100, 10_000);
    }

    function test_medianFollowsWeight() public {
        assertEq(_vote([uint24(500), 3000, 8000], [uint64(0.2e18), 0.3e18, 0.5e18]), 3000); // half reached at 3000
        assertEq(_vote([uint24(500), 3000, 8000], [uint64(0.2e18), 0.2e18, 0.6e18]), 8000);
        assertEq(_vote([uint24(8000), 500, 3000], [uint64(0.1e18), 0.6e18, 0.3e18]), 500); // order independent
    }

    function test_silentCuratorsCountAsCurrentFee() public {
        assertEq(_vote([uint24(0), 0, 9000], [uint64(0.3e18), 0.3e18, 0.4e18]), 3000, "a minority moved the fee");
        assertEq(_vote([uint24(0), 0, 0], [uint64(0.3e18), 0.3e18, 0.4e18]), 3000);
    }

    function testFuzz_medianIsWithinBounds(uint24[3] memory f, uint64[3] memory w) public {
        for (uint256 i; i < 3; ++i) {
            w[i] = uint64(bound(w[i], 0, 0.33e18));
        }
        uint24 m = _vote(f, w);
        assertGe(m, 100);
        assertLe(m, 10_000);
    }
}
