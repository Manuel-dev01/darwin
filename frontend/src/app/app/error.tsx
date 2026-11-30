"use client";
import Link from "next/link";

export default function AppError({ error, reset }: { error: Error & { digest?: string }; reset: () => void }) {
  return (
    <div className="stack rule" style={{ padding: "56px 0", gap: 12, alignItems: "flex-start" }}>
      <h6 className="mute">Something broke on this page</h6>
      <h1>This view hit an error</h1>
      <p className="mute" style={{ fontSize: 15, maxWidth: "60ch" }}>
        On-chain state is unaffected and withdrawals stay open. {error.message ? `Details: ${error.message}` : ""}
      </p>
      <div className="row wrapflex" style={{ gap: 10 }}>
        <button className="btn btn-primary" onClick={() => reset()}>
          Try again
        </button>
        <Link className="btn btn-secondary" href="/app">
          Back to the overview
        </Link>
      </div>
    </div>
  );
}
