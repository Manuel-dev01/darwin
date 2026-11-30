"use client";
import type { Abi } from "viem";
import { darwinHookAbi } from "@/abi/generated";
import { D, POOL_KEY } from "@/lib/deployment";
import { ago, units } from "@/lib/format";
import { useTx, useWallet } from "@/lib/wallet";
import { useUser } from "@/lib/user";
import { useNow } from "@/components/hooks";
import { TxNote } from "@/components/TxNote";

/**
 * The connected wallet's exit claim (stake + vested fees of a sleeve it curated). It is keyed by address in the
 * contract, so it is shown wherever a curator looks, including after their old slot was reused by someone else.
 */
export function ExitClaim() {
  const w = useWallet();
  const now = useNow();
  const t = useTx();
  const u = useUser(w.address);
  const state = u.data ? { shares: u.data.exitShares, unlockAt: u.data.exitUnlockAt } : null;
  if (!state || state.shares === 0n) return null;
  const locked = now < state.unlockAt;
  return (
    <section className="stack surface" style={{ padding: 20, gap: 10 }}>
      <h4>Your exit claim</h4>
      <span className="small">
        {units(state.shares, 12, 2)} shares (stake + vested fees) {locked ? `unlock in ${ago(state.unlockAt - now).replace(" ago", "")}` : "are claimable now"}.
      </span>
      <button className="btn btn-primary btn-left" disabled={locked || t.status === "wallet" || t.status === "confirming"} onClick={() => t.run({ address: D.hook, abi: darwinHookAbi as Abi, functionName: "claimExit", args: [POOL_KEY] })}>
        Claim exit shares
      </button>
      <TxNote t={t} ok="Shares paid to your wallet." />
    </section>
  );
}
