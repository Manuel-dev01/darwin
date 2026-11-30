"use client";
import type { TxState } from "@/lib/wallet";
import { txUrl } from "@/lib/deployment";

/** Inline status for one transaction: waiting for the wallet, confirming, confirmed or reverted (with the reason). */
export function TxNote({ t, ok }: { t: TxState; ok: string }) {
  if (t.status === "idle") return null;
  if (t.status === "wallet") return <span className="xs mute">Confirm in your wallet…</span>;
  if (t.status === "confirming")
    return (
      <span className="xs mute">
        Confirming…{" "}
        {t.hash && (
          <a href={txUrl(t.hash)} target="_blank" rel="noreferrer">
            view ↗
          </a>
        )}
      </span>
    );
  if (t.status === "success")
    return (
      <div className="stack small" style={{ border: "2px solid var(--color-text)", padding: "10px 12px", gap: 4 }}>
        <strong>{ok}</strong>
        <span className="mute">Confirmed in block {t.block?.toLocaleString("en-US")}.</span>
        {t.hash && (
          <a href={txUrl(t.hash)} target="_blank" rel="noreferrer">
            View on Uniscan ↗
          </a>
        )}
      </div>
    );
  return (
    <div className="stack small" style={{ border: "2px solid var(--color-accent)", padding: "10px 12px", gap: 4 }} role="alert">
      <strong className="neg">Transaction {t.hash ? "reverted" : "not sent"}</strong>
      <span>{t.error}</span>
      {t.hash && (
        <a href={txUrl(t.hash)} target="_blank" rel="noreferrer">
          View on Uniscan ↗
        </a>
      )}
    </div>
  );
}
