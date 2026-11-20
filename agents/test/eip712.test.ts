import { existsSync, readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { concat, keccak256, pad, toHex, type Hex } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import {
  RANGE_UPDATE_TYPES,
  buildDomain,
  digest,
  domainSeparator,
  rangeUpdateTypehash,
  recoverRangeUpdateSigner,
  signRangeUpdate,
  structHash,
  toSubmitTuple,
  type RangeUpdate,
} from "../src/lib/eip712.js";

// Test-only key 0x...0a11ce (well-known, never funded).
const ALICE_KEY = pad(toHex(0xa11ce), { size: 32 });
const VERIFYING = "0x000000000000000000000000000000000000dEaD" as const;
const domain = buildDomain(1301, VERIFYING);
const msg: RangeUpdate = {
  poolId: pad(toHex(1), { size: 32 }),
  baseLower: -600,
  baseUpper: 600,
  limitLower: 60,
  limitUpper: 660,
  nonce: 1n,
  validUntil: 2000000000n,
};

// Cross-checked against a Solidity computation (forge): keccak256("\x19\x01" || domainSeparator || structHash).
const EXPECTED_TYPEHASH = "0x4750917ed301049c654a91b8c68a4c3a88aa7f9117af7253aa49b0ba23372383";
const EXPECTED_DOMAIN_SEPARATOR = "0x15eae8a2f76ad2ced6c12d954f0966758ce0ddcd6f6a46b998187876d734d37d";
const EXPECTED_DIGEST = "0xf362352435638f09b0500f3c2526c1c5d96aa16be955a38cee7ec091fc2dbd2d";
const EXPECTED_SIGNER = "0xe05fcC23807536bEe418f142D19fa0d21BB0cfF7";

describe("EIP-712 RangeUpdate", () => {
  it("uses the exact type string", () => {
    expect(rangeUpdateTypehash()).toBe(EXPECTED_TYPEHASH);
    expect(RANGE_UPDATE_TYPES.RangeUpdate.map((f) => `${f.type} ${f.name}`).join(",")).toBe(
      "bytes32 poolId,int24 baseLower,int24 baseUpper,int24 limitLower,int24 limitUpper,uint64 nonce,uint64 validUntil",
    );
  });

  it("domain separator matches Solidity", () => {
    expect(domainSeparator(domain)).toBe(EXPECTED_DOMAIN_SEPARATOR);
    expect(keccak256(concat(["0x1901", domainSeparator(domain), structHash(msg)]))).toBe(EXPECTED_DIGEST);
    expect(domain).toEqual({ name: "Darwin SignedRangeStrategy", version: "1", chainId: 1301, verifyingContract: VERIFYING });
  });

  it("digest is deterministic and matches the Solidity vector", () => {
    const d = digest(domain, msg);
    console.log(`RangeUpdate digest vector: ${d}`);
    expect(d).toBe(EXPECTED_DIGEST);
    expect(digest(domain, { ...msg })).toBe(d);
    expect(d).toMatchInlineSnapshot(`"0xf362352435638f09b0500f3c2526c1c5d96aa16be955a38cee7ec091fc2dbd2d"`);
  });

  it("any field change changes the digest", () => {
    const d = digest(domain, msg);
    expect(digest(domain, { ...msg, nonce: 2n })).not.toBe(d);
    expect(digest(domain, { ...msg, baseLower: -660 })).not.toBe(d);
    expect(digest(buildDomain(1, VERIFYING), msg)).not.toBe(d);
  });

  it("signature recovers the signer", async () => {
    const account = privateKeyToAccount(ALICE_KEY);
    expect(account.address).toBe(EXPECTED_SIGNER);
    const sig = await signRangeUpdate(account, domain, msg);
    expect(sig).toMatch(/^0x[0-9a-f]{130}$/);
    expect(await recoverRangeUpdateSigner(domain, msg, sig)).toBe(account.address);
    // a signature over a different message does not recover to the signer
    expect(await recoverRangeUpdateSigner(domain, { ...msg, nonce: 2n }, sig)).not.toBe(account.address);
  });

  it("submit tuple keeps field order", () => {
    expect(Object.keys(toSubmitTuple(msg))).toEqual([
      "poolId",
      "baseLower",
      "baseUpper",
      "limitLower",
      "limitUpper",
      "nonce",
      "validUntil",
    ]);
  });
});

// Vector pinned by the Solidity SignedRangeStrategy tests (test/unit/strategies/signed_range_vector.json),
// same inputs but verifyingContract 0x...DA2117.
const SOL_VERIFYING = "0x0000000000000000000000000000000000DA2117" as const;
const SOL_VECTOR = {
  structHash: "0x0fbb1ffe98e9a20ac1fd02b81b767acf76dcc4d16ad28103a187977cda5f68d8",
  domainSeparator: "0xd9c31d926420105de7831938b9d1696a1e39c13819938be5da2f7819725e5ba0",
  digest: "0x7efdee0c61a5555b462326c4a65e0d8cc52268ad9a5ea5bd5463e0a70286431f",
  signature:
    "0x76414d1ffd05441ba2ef1bf4b218ba0c8da7cc293c999acfd929bd8f28b01aa64b5174949cb24ec4fb3174cb878fa4f785e1878e1d49a150eac9f524fbb3b73c1b",
} as const;

describe("EIP-712 cross-check with SignedRangeStrategy.sol", () => {
  const solDomain = buildDomain(1301, SOL_VERIFYING);

  it("struct hash, domain separator, digest and signature match the Solidity vector", async () => {
    expect(structHash(msg)).toBe(SOL_VECTOR.structHash);
    expect(domainSeparator(solDomain)).toBe(SOL_VECTOR.domainSeparator);
    expect(digest(solDomain, msg)).toBe(SOL_VECTOR.digest);
    const sig = await signRangeUpdate(privateKeyToAccount(ALICE_KEY), solDomain, msg);
    expect(sig).toBe(SOL_VECTOR.signature); // RFC 6979 deterministic signatures
    expect(await recoverRangeUpdateSigner(solDomain, msg, sig)).toBe(EXPECTED_SIGNER);
  });

  const vectorFile = new URL("../../test/unit/strategies/signed_range_vector.json", import.meta.url);
  it.skipIf(!existsSync(vectorFile))("agrees with the vector JSON in the contracts tree, when present", () => {
    const v = JSON.parse(readFileSync(vectorFile, "utf8")) as {
      domain: { chainId: number; verifyingContract: Hex };
      message: { poolId: Hex; baseLower: number; baseUpper: number; limitLower: number; limitUpper: number; nonce: number; validUntil: number };
      signer: string;
      typeHash: Hex;
      structHash: Hex;
      domainSeparator: Hex;
      digest: Hex;
    };
    const d = buildDomain(v.domain.chainId, v.domain.verifyingContract);
    const m: RangeUpdate = { ...v.message, nonce: BigInt(v.message.nonce), validUntil: BigInt(v.message.validUntil) };
    expect(rangeUpdateTypehash()).toBe(v.typeHash);
    expect(structHash(m)).toBe(v.structHash);
    expect(domainSeparator(d)).toBe(v.domainSeparator);
    expect(digest(d, m)).toBe(v.digest);
    expect(v.signer).toBe(EXPECTED_SIGNER);
  });
});
