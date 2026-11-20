/**
 * EIP-712 schema for SignedRangeStrategy range updates. The Solidity side must use exactly this domain and type.
 */
import {
  domainSeparator as viemDomainSeparator,
  getAddress,
  hashStruct,
  hashTypedData,
  keccak256,
  recoverTypedDataAddress,
  toHex,
  type Address,
  type Hex,
  type LocalAccount,
  type TypedDataDomain,
} from "viem";

export const DOMAIN_NAME = "Darwin SignedRangeStrategy";
export const DOMAIN_VERSION = "1";

export const RANGE_UPDATE_TYPE_STRING =
  "RangeUpdate(bytes32 poolId,int24 baseLower,int24 baseUpper,int24 limitLower,int24 limitUpper,uint64 nonce,uint64 validUntil)";

export const RANGE_UPDATE_TYPES = {
  RangeUpdate: [
    { name: "poolId", type: "bytes32" },
    { name: "baseLower", type: "int24" },
    { name: "baseUpper", type: "int24" },
    { name: "limitLower", type: "int24" },
    { name: "limitUpper", type: "int24" },
    { name: "nonce", type: "uint64" },
    { name: "validUntil", type: "uint64" },
  ],
} as const;

export interface RangeUpdate {
  poolId: Hex;
  baseLower: number;
  baseUpper: number;
  limitLower: number;
  limitUpper: number;
  nonce: bigint;
  validUntil: bigint;
}

export function buildDomain(chainId: number, verifyingContract: Address): TypedDataDomain {
  // getAddress normalises casing (it does not reject a non-EIP-55 mixed-case input).
  return { name: DOMAIN_NAME, version: DOMAIN_VERSION, chainId, verifyingContract: getAddress(verifyingContract) };
}

export function rangeUpdateTypehash(): Hex {
  return keccak256(toHex(RANGE_UPDATE_TYPE_STRING));
}

function typedData(domain: TypedDataDomain, message: RangeUpdate) {
  return { domain, types: RANGE_UPDATE_TYPES, primaryType: "RangeUpdate", message } as const;
}

/** EIP-712 domain separator (what the contract's `_domainSeparatorV4()` must return). */
export function domainSeparator(domain: TypedDataDomain): Hex {
  return viemDomainSeparator({ domain });
}

/** hashStruct(RangeUpdate). */
export function structHash(message: RangeUpdate): Hex {
  return hashStruct({ data: message, primaryType: "RangeUpdate", types: RANGE_UPDATE_TYPES });
}

/** The EIP-712 digest the contract should recover against: keccak256(0x1901 || domainSeparator || structHash). */
export function digest(domain: TypedDataDomain, message: RangeUpdate): Hex {
  return hashTypedData(typedData(domain, message));
}

export async function signRangeUpdate(account: LocalAccount, domain: TypedDataDomain, message: RangeUpdate): Promise<Hex> {
  return account.signTypedData(typedData(domain, message));
}

export async function recoverRangeUpdateSigner(
  domain: TypedDataDomain,
  message: RangeUpdate,
  signature: Hex,
): Promise<Address> {
  return recoverTypedDataAddress({ ...typedData(domain, message), signature });
}

/** Tuple form for `submit((bytes32,int24,int24,int24,int24,uint64,uint64),bytes)`. */
export function toSubmitTuple(u: RangeUpdate) {
  return {
    poolId: u.poolId,
    baseLower: u.baseLower,
    baseUpper: u.baseUpper,
    limitLower: u.limitLower,
    limitUpper: u.limitUpper,
    nonce: u.nonce,
    validUntil: u.validUntil,
  } as const;
}
