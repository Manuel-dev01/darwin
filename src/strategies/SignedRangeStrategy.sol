// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {EIP712} from "solady/utils/EIP712.sol";
import {SignatureCheckerLib} from "solady/utils/SignatureCheckerLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IDarwinStrategy} from "../interfaces/IDarwinStrategy.sol";
import {StrategyLib} from "./StrategyLib.sol";

/// @title SignedRangeStrategy
/// @notice Ranges chosen off-chain by a curator agent and delivered as EIP-712 signed updates that anyone may relay.
/// @dev The signer is an EOA or an ERC-1271 wallet. `submit` checks the signature, a strictly increasing per-pool
///      nonce and the expiry, then stores the update in one slot. `proposeRanges` does no signature work: it serves
///      the stored update while it is unexpired, its base is aligned, inside the usable ticks and still contains the
///      oracle tick. The stored limit is kept only if it is also aligned, in bounds and still one-sided around the
///      oracle tick; otherwise it is dropped. In every other case (no update, expired, price left the base) it
///      returns a symmetric fallback base of +-fallbackHalfWidth around the floored oracle tick with no limit, so a
///      stale or offline agent degrades to a safe, near-passive range instead of failing the rebalance. The hook still
///      enforces every guardrail (width, offset) on whatever is returned.
contract SignedRangeStrategy is IDarwinStrategy, EIP712 {
    /// @notice A signed range update for one pool.
    struct RangeUpdate {
        bytes32 poolId;
        int24 baseLower;
        int24 baseUpper;
        int24 limitLower;
        int24 limitUpper;
        uint64 nonce;
        uint64 validUntil;
    }

    /// @notice The latest accepted update of a pool, packed in one slot.
    struct StoredUpdate {
        int24 baseLower;
        int24 baseUpper;
        int24 limitLower;
        int24 limitUpper;
        uint64 nonce;
        uint64 validUntil;
    }

    error ZeroSigner();
    error BadFallbackWidth();
    error InvalidSignature();
    error NonceNotIncreasing(uint64 nonce, uint64 lastNonce);
    error UpdateExpired(uint64 validUntil);

    /// @notice Emitted when a signed update is accepted.
    event RangeUpdated(
        bytes32 indexed poolId,
        uint64 indexed nonce,
        int24 baseLower,
        int24 baseUpper,
        int24 limitLower,
        int24 limitUpper,
        uint64 validUntil
    );

    /// @notice EIP-712 type hash of `RangeUpdate`.
    bytes32 public constant RANGE_UPDATE_TYPEHASH = keccak256(
        "RangeUpdate(bytes32 poolId,int24 baseLower,int24 baseUpper,int24 limitLower,int24 limitUpper,"
        "uint64 nonce,uint64 validUntil)"
    );

    /// @notice The curator agent whose signatures are accepted (EOA or ERC-1271 contract).
    address public immutable signer;
    /// @notice Half-width in ticks of the fallback base (rounded up to whole spacings).
    int24 public immutable fallbackHalfWidth;

    /// @notice Latest accepted update per pool.
    mapping(bytes32 poolId => StoredUpdate) public updates;

    /// @param signer_ the curator agent (EOA or ERC-1271 wallet)
    /// @param fallbackHalfWidth_ fallback base half-width in ticks (> 0)
    constructor(address signer_, int24 fallbackHalfWidth_) {
        if (signer_ == address(0)) revert ZeroSigner();
        if (fallbackHalfWidth_ <= 0) revert BadFallbackWidth();
        signer = signer_;
        fallbackHalfWidth = fallbackHalfWidth_;
    }

    /// @notice Highest nonce accepted for `poolId` (0 if none).
    /// @param poolId the Darwin pool
    function lastNonce(bytes32 poolId) external view returns (uint64) {
        return updates[poolId].nonce;
    }

    /// @notice The EIP-712 domain separator for this contract on this chain.
    function DOMAIN_SEPARATOR() external view returns (bytes32) {
        return _domainSeparator();
    }

    /// @notice EIP-712 struct hash of `u`.
    /// @param u the update
    function structHash(RangeUpdate calldata u) public pure returns (bytes32) {
        return keccak256(
            abi.encode(
                RANGE_UPDATE_TYPEHASH,
                u.poolId,
                u.baseLower,
                u.baseUpper,
                u.limitLower,
                u.limitUpper,
                u.nonce,
                u.validUntil
            )
        );
    }

    /// @notice The EIP-712 digest the signer signs for `u`.
    /// @param u the update
    function hashRangeUpdate(RangeUpdate calldata u) public view returns (bytes32) {
        return _hashTypedData(structHash(u));
    }

    /// @notice Stores a signed update. Anyone may relay it.
    /// @param u the update
    /// @param signature the signer's signature over `hashRangeUpdate(u)` (65-byte, 64-byte EIP-2098, or ERC-1271)
    function submit(RangeUpdate calldata u, bytes calldata signature) external {
        uint64 last = updates[u.poolId].nonce;
        if (u.nonce <= last) revert NonceNotIncreasing(u.nonce, last);
        if (block.timestamp > u.validUntil) revert UpdateExpired(u.validUntil);
        if (!SignatureCheckerLib.isValidSignatureNowCalldata(signer, hashRangeUpdate(u), signature)) {
            revert InvalidSignature();
        }
        updates[u.poolId] = StoredUpdate(u.baseLower, u.baseUpper, u.limitLower, u.limitUpper, u.nonce, u.validUntil);
        emit RangeUpdated(u.poolId, u.nonce, u.baseLower, u.baseUpper, u.limitLower, u.limitUpper, u.validUntil);
    }

    /// @inheritdoc IDarwinStrategy
    function proposeRanges(bytes32 poolId, int24 oracleTick, int24, int24 tickSpacing)
        external
        view
        returns (RangeProposal memory r)
    {
        StoredUpdate memory s = updates[poolId];
        if (
            s.nonce != 0 && block.timestamp <= s.validUntil && s.baseLower <= oracleTick && oracleTick < s.baseUpper
                && _usable(s.baseLower, s.baseUpper, tickSpacing)
        ) {
            r.baseLower = s.baseLower;
            r.baseUpper = s.baseUpper;
            if (
                s.limitLower != s.limitUpper && (s.limitLower > oracleTick || s.limitUpper <= oracleTick)
                    && _usable(s.limitLower, s.limitUpper, tickSpacing)
            ) {
                r.limitLower = s.limitLower;
                r.limitUpper = s.limitUpper;
            }
            return r;
        }
        return StrategyLib.base(oracleTick, tickSpacing, StrategyLib.ceilDiv(fallbackHalfWidth, tickSpacing), 0);
    }

    function _usable(int24 lower, int24 upper, int24 tickSpacing) private pure returns (bool) {
        return lower < upper && lower % tickSpacing == 0 && upper % tickSpacing == 0
            && lower >= TickMath.minUsableTick(tickSpacing) && upper <= TickMath.maxUsableTick(tickSpacing);
    }

    function _domainNameAndVersion() internal pure override returns (string memory name, string memory version) {
        name = "Darwin SignedRangeStrategy";
        version = "1";
    }
}
