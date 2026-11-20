// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {IDarwinStrategy} from "../../../src/interfaces/IDarwinStrategy.sol";
import {SignedRangeStrategy} from "../../../src/strategies/SignedRangeStrategy.sol";
import {StrategyTestBase} from "./StrategyTestBase.t.sol";

/// @notice Minimal ERC-1271 wallet: valid iff the 65-byte signature recovers to `owner`.
contract MockERC1271Wallet {
    address public immutable owner;

    constructor(address owner_) {
        owner = owner_;
    }

    function isValidSignature(bytes32 hash, bytes calldata sig) external view returns (bytes4) {
        if (sig.length != 65) return 0xffffffff;
        bytes32 r = bytes32(sig[0:32]);
        bytes32 s = bytes32(sig[32:64]);
        uint8 v = uint8(sig[64]);
        return ecrecover(hash, v, r, s) == owner ? bytes4(0x1626ba7e) : bytes4(0xffffffff);
    }
}

contract SignedRangeStrategyTest is StrategyTestBase {
    uint256 internal constant PK = 0xA11CE;
    uint64 internal constant T0 = 1_000_000;
    address internal signer;
    SignedRangeStrategy internal s;

    // test vector (chain 1301, strategy at VECTOR_ADDR, signer key 0xA11CE, fallbackHalfWidth 600)
    address internal constant VECTOR_ADDR = address(uint160(0xDA2117));
    address internal constant V_SIGNER = 0xe05fcC23807536bEe418f142D19fa0d21BB0cfF7;
    bytes32 internal constant V_TYPEHASH = 0x4750917ed301049c654a91b8c68a4c3a88aa7f9117af7253aa49b0ba23372383;
    bytes32 internal constant V_STRUCT_HASH = 0x0fbb1ffe98e9a20ac1fd02b81b767acf76dcc4d16ad28103a187977cda5f68d8;
    bytes32 internal constant V_DOMAIN_SEPARATOR = 0xd9c31d926420105de7831938b9d1696a1e39c13819938be5da2f7819725e5ba0;
    bytes32 internal constant V_DIGEST = 0x7efdee0c61a5555b462326c4a65e0d8cc52268ad9a5ea5bd5463e0a70286431f;
    bytes32 internal constant V_R = 0x76414d1ffd05441ba2ef1bf4b218ba0c8da7cc293c999acfd929bd8f28b01aa6;
    bytes32 internal constant V_S = 0x4b5174949cb24ec4fb3174cb878fa4f785e1878e1d49a150eac9f524fbb3b73c;
    uint8 internal constant V_V = 27;

    function setUp() public {
        signer = vm.addr(PK);
        s = new SignedRangeStrategy(signer, 600);
        vm.warp(T0);
    }

    function _u(int24 bl, int24 bu, int24 ll, int24 lu, uint64 nonce, uint64 validUntil)
        internal
        pure
        returns (SignedRangeStrategy.RangeUpdate memory)
    {
        return SignedRangeStrategy.RangeUpdate(POOL, bl, bu, ll, lu, nonce, validUntil);
    }

    function _sign(SignedRangeStrategy strat, uint256 pk, SignedRangeStrategy.RangeUpdate memory u)
        internal
        view
        returns (bytes memory)
    {
        (uint8 v, bytes32 r, bytes32 ss) = vm.sign(pk, strat.hashRangeUpdate(u));
        return abi.encodePacked(r, ss, v);
    }

    function _submit(SignedRangeStrategy.RangeUpdate memory u) internal {
        s.submit(u, _sign(s, PK, u));
    }

    function _assertFallback(IDarwinStrategy.RangeProposal memory r, int24 floored) internal pure {
        assertEq(r.baseLower, floored - 600);
        assertEq(r.baseUpper, floored + 600);
        assertEq(r.limitLower, r.limitUpper);
    }

    // ------------------------------------------------------------------ submit

    function test_constructorValidates() public {
        vm.expectRevert(SignedRangeStrategy.ZeroSigner.selector);
        new SignedRangeStrategy(address(0), 600);
        vm.expectRevert(SignedRangeStrategy.BadFallbackWidth.selector);
        new SignedRangeStrategy(signer, 0);
    }

    function test_validSignatureAcceptedFromAnyRelayer() public {
        SignedRangeStrategy.RangeUpdate memory u = _u(-600, 600, 60, 660, 1, T0 + 600);
        bytes memory sig = _sign(s, PK, u);
        vm.expectEmit(true, true, false, true, address(s));
        emit SignedRangeStrategy.RangeUpdated(POOL, 1, -600, 600, 60, 660, T0 + 600);
        vm.prank(address(0xCAFE));
        s.submit(u, sig);
        assertEq(s.lastNonce(POOL), 1);

        (IDarwinStrategy.RangeProposal memory r, uint256 g) = _call(s, POOL, 30, 30, 60);
        console2.log("SignedRangeStrategy gas (stored update):", g);
        assertEq(r.baseLower, -600);
        assertEq(r.baseUpper, 600);
        assertEq(r.limitLower, 60);
        assertEq(r.limitUpper, 660);
        assertTrue(gh.check(r, 30, _params(60)));
    }

    function test_compactSignatureAccepted() public {
        SignedRangeStrategy.RangeUpdate memory u = _u(-600, 600, 0, 0, 1, T0 + 600);
        (bytes32 r, bytes32 vs) = vm.signCompact(PK, s.hashRangeUpdate(u));
        s.submit(u, abi.encodePacked(r, vs));
        assertEq(s.lastNonce(POOL), 1);
    }

    function test_wrongSignerReverts() public {
        SignedRangeStrategy.RangeUpdate memory u = _u(-600, 600, 0, 0, 1, T0 + 600);
        bytes memory sig = _sign(s, 0xB0B, u);
        vm.expectRevert(SignedRangeStrategy.InvalidSignature.selector);
        s.submit(u, sig);
        vm.expectRevert(SignedRangeStrategy.InvalidSignature.selector);
        s.submit(u, hex"1234");
    }

    function test_replayAndOldNonceRevert() public {
        SignedRangeStrategy.RangeUpdate memory u5 = _u(-600, 600, 0, 0, 5, T0 + 600);
        bytes memory sig5 = _sign(s, PK, u5);
        s.submit(u5, sig5);
        vm.expectRevert(abi.encodeWithSelector(SignedRangeStrategy.NonceNotIncreasing.selector, 5, 5));
        s.submit(u5, sig5);
        SignedRangeStrategy.RangeUpdate memory u3 = _u(-1200, 1200, 0, 0, 3, T0 + 600);
        bytes memory sig3 = _sign(s, PK, u3);
        vm.expectRevert(abi.encodeWithSelector(SignedRangeStrategy.NonceNotIncreasing.selector, 3, 5));
        s.submit(u3, sig3);
        // nonces are per pool: another pool starts at zero
        SignedRangeStrategy.RangeUpdate memory other = u3;
        other.poolId = bytes32(uint256(2));
        s.submit(other, _sign(s, PK, other));
        assertEq(s.lastNonce(bytes32(uint256(2))), 3);
    }

    function test_expiredReverts() public {
        SignedRangeStrategy.RangeUpdate memory u = _u(-600, 600, 0, 0, 1, T0 - 1);
        bytes memory sig = _sign(s, PK, u);
        vm.expectRevert(abi.encodeWithSelector(SignedRangeStrategy.UpdateExpired.selector, T0 - 1));
        s.submit(u, sig);
        u.validUntil = T0; // inclusive
        s.submit(u, _sign(s, PK, u));
    }

    function test_tamperedFieldReverts() public {
        SignedRangeStrategy.RangeUpdate memory u = _u(-600, 600, 60, 660, 1, T0 + 600);
        bytes memory sig = _sign(s, PK, u);
        for (uint256 i; i < 7; ++i) {
            SignedRangeStrategy.RangeUpdate memory t = _u(-600, 600, 60, 660, 1, T0 + 600); // fresh copy
            if (i == 0) t.poolId = bytes32(uint256(9));
            if (i == 1) t.baseLower = -660;
            if (i == 2) t.baseUpper = 660;
            if (i == 3) t.limitLower = 0;
            if (i == 4) t.limitUpper = 720;
            if (i == 5) t.nonce = 2;
            if (i == 6) t.validUntil = T0 + 601;
            vm.expectRevert(SignedRangeStrategy.InvalidSignature.selector);
            s.submit(t, sig);
        }
        // and a signature for another deployment (different verifyingContract) is rejected
        SignedRangeStrategy twin = new SignedRangeStrategy(signer, 600);
        bytes memory twinSig = _sign(twin, PK, u);
        vm.expectRevert(SignedRangeStrategy.InvalidSignature.selector);
        s.submit(u, twinSig);
        s.submit(u, sig); // the untampered original still goes through
    }

    function test_erc1271Signer() public {
        uint256 ownerPk = 0x0123;
        MockERC1271Wallet wallet = new MockERC1271Wallet(vm.addr(ownerPk));
        SignedRangeStrategy ws = new SignedRangeStrategy(address(wallet), 600);
        SignedRangeStrategy.RangeUpdate memory u = _u(-600, 600, 0, 0, 1, T0 + 600);
        bytes memory bad = _sign(ws, PK, u);
        vm.expectRevert(SignedRangeStrategy.InvalidSignature.selector);
        ws.submit(u, bad);
        ws.submit(u, _sign(ws, ownerPk, u));
        assertEq(ws.lastNonce(POOL), 1);
    }

    // ------------------------------------------------------------------ proposeRanges

    function test_noUpdateFallsBack() public view {
        (IDarwinStrategy.RangeProposal memory r, uint256 g) = _call(s, POOL, -61, -61, 60);
        console2.log("SignedRangeStrategy gas (fallback):", g);
        _assertFallback(r, -120);
    }

    function test_expiredUpdateFallsBack() public {
        _submit(_u(-600, 600, 60, 660, 1, T0 + 100));
        vm.warp(T0 + 100);
        (IDarwinStrategy.RangeProposal memory r,) = _call(s, POOL, 30, 30, 60);
        assertEq(r.limitUpper, 660, "still valid at validUntil");
        vm.warp(T0 + 101);
        (r,) = _call(s, POOL, 30, 30, 60);
        _assertFallback(r, 0);
    }

    function test_priceLeftBaseFallsBack() public {
        _submit(_u(-600, 600, 60, 660, 1, T0 + 600));
        (IDarwinStrategy.RangeProposal memory r,) = _call(s, POOL, 600, 600, 60); // upper edge is outside
        _assertFallback(r, 600);
        (r,) = _call(s, POOL, -601, -601, 60);
        _assertFallback(r, -660);
    }

    function test_staleLimitDroppedBaseKept() public {
        _submit(_u(-600, 600, 60, 660, 1, T0 + 600));
        (IDarwinStrategy.RangeProposal memory r,) = _call(s, POOL, 100, 100, 60); // oracle moved into the limit
        assertEq(r.baseLower, -600);
        assertEq(r.baseUpper, 600);
        assertEq(r.limitLower, r.limitUpper);
        assertTrue(gh.check(r, 100, _params(60)) == false);
        // spacing 200: base still aligned, limit (60, 660) is not -> limit dropped
        (r,) = _call(s, POOL, 30, 30, 200);
        assertEq(r.baseLower, -600);
        assertEq(r.limitLower, r.limitUpper);
    }

    function test_misalignedBaseFallsBack() public {
        _submit(_u(-610, 600, 0, 0, 1, T0 + 600));
        (IDarwinStrategy.RangeProposal memory r,) = _call(s, POOL, 30, 30, 60);
        _assertFallback(r, 0);
        (r,) = _call(s, POOL, 30, 30, 10); // aligned at spacing 10
        assertEq(r.baseLower, -610);
    }

    function testFuzz_fallbackPassesGuardrails(int256 oracleRaw, int256 poolRaw, uint256 tsI) public {
        int24 ts = _ts(tsI);
        int24 o = _oracle(oracleRaw);
        _assertProposalOk(s, POOL, o, _poolNear(o, poolRaw), ts);
        int24 any = _oracleAnywhere(oracleRaw, ts);
        _assertProposalOk(s, POOL, any, any, ts);
    }

    function testFuzz_storedUpdatePassesGuardrails(int256 oracleRaw, int256 poolRaw, bool expired) public {
        _submit(_u(-600, 600, 60, 660, 1, T0 + 600));
        if (expired) vm.warp(T0 + 601);
        int24 o = int24(bound(oracleRaw, -2_000, 2_000));
        (IDarwinStrategy.RangeProposal memory r,) = _assertProposalOk(s, POOL, o, _poolNear(o, poolRaw), 60);
        if (!expired && o >= -600 && o < 600) {
            assertEq(r.baseLower, -600);
            assertEq(r.baseUpper, 600);
            assertEq(r.limitLower != r.limitUpper, o < 60, "limit kept only while still one-sided");
        } else {
            int24 a = o >= 0 ? o / 60 * 60 : -((-o + 59) / 60) * 60;
            _assertFallback(r, a);
        }
    }

    // ------------------------------------------------------------------ test vector

    function test_vector() public {
        vm.chainId(1301);
        deployCodeTo("SignedRangeStrategy.sol:SignedRangeStrategy", abi.encode(signer, int24(600)), VECTOR_ADDR);
        SignedRangeStrategy v = SignedRangeStrategy(VECTOR_ADDR);
        SignedRangeStrategy.RangeUpdate memory u =
            SignedRangeStrategy.RangeUpdate(bytes32(uint256(1)), -600, 600, 60, 660, 1, 2_000_000_000);

        bytes32 typeHash = keccak256(
            "RangeUpdate(bytes32 poolId,int24 baseLower,int24 baseUpper,int24 limitLower,int24 limitUpper,"
            "uint64 nonce,uint64 validUntil)"
        );
        bytes32 structHash = keccak256(
            abi.encode(typeHash, u.poolId, u.baseLower, u.baseUpper, u.limitLower, u.limitUpper, u.nonce, u.validUntil)
        );
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("Darwin SignedRangeStrategy"),
                keccak256("1"),
                uint256(1301),
                VECTOR_ADDR
            )
        );
        bytes32 digest = keccak256(abi.encodePacked(hex"1901", domain, structHash));
        (uint8 sv, bytes32 sr, bytes32 ss) = vm.sign(PK, digest);

        // pinned values (also in signed_range_vector.json for the TypeScript agent)
        assertEq(signer, V_SIGNER);
        assertEq(typeHash, V_TYPEHASH);
        assertEq(structHash, V_STRUCT_HASH);
        assertEq(domain, V_DOMAIN_SEPARATOR);
        assertEq(digest, V_DIGEST);
        assertEq(sr, V_R);
        assertEq(ss, V_S);
        assertEq(sv, V_V);

        // independent reconstruction matches the contract
        assertEq(v.RANGE_UPDATE_TYPEHASH(), typeHash);
        assertEq(v.structHash(u), structHash);
        assertEq(v.DOMAIN_SEPARATOR(), domain);
        assertEq(v.hashRangeUpdate(u), digest);

        console2.log("signer");
        console2.log(signer);
        console2.log("typehash");
        console2.logBytes32(typeHash);
        console2.log("structHash");
        console2.logBytes32(structHash);
        console2.log("domainSeparator");
        console2.logBytes32(domain);
        console2.log("digest");
        console2.logBytes32(digest);
        console2.log("r");
        console2.logBytes32(sr);
        console2.log("s");
        console2.logBytes32(ss);
        console2.log("v");
        console2.log(sv);
        console2.log("signature");
        console2.logBytes(abi.encodePacked(sr, ss, sv));

        vm.warp(1_900_000_000);
        v.submit(u, abi.encodePacked(sr, ss, sv));
        assertEq(v.lastNonce(u.poolId), 1);
    }
}
