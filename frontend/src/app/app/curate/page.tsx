"use client";
import Link from "next/link";
import { useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { formatUnits, isAddress, parseUnits, type Abi, type Address } from "viem";
import { darwinHookAbi, strategyAbi } from "@/abi/generated";
import { publicClient } from "@/lib/chain";
import { D, POOL_ID, POOL_KEY, SHARE_DECIMALS, STRATEGIES } from "@/lib/deployment";
import { usePool, type Snapshot } from "@/lib/pool";
import { useUser } from "@/lib/user";
import { useTx, useWallet } from "@/lib/wallet";
import { num, short, units } from "@/lib/format";
import { priceFromTick, probationPasses } from "@/lib/math";
import { TxNote } from "@/components/TxNote";
import { WalletButton } from "@/components/AppShell";
import { StatusTag } from "@/components/ui";
import { ExitClaim } from "@/components/ExitClaim";

const tickOf = (sqrt: bigint) => Math.floor((2 * Math.log(Number(sqrt) / 2 ** 96)) / Math.log(1.0001));

export default function Curate() {
  const { data: p } = usePool();
  const w = useWallet();
  const mine = p && w.address ? p.sleeves.filter((s) => s.raw.curator.toLowerCase() === w.address!.toLowerCase() && (s.status === "Probation" || s.status === "Live") && !s.isPassive) : [];
  const current = mine[0];
  const idx = !current ? 0 : current.status === "Probation" ? 1 : 2;
  const stages = ["Register", "Probation", "Live", "Compete"];

  return (
    <>
      <div className="stack" style={{ gap: 14 }}>
        <h1>Become a curator</h1>
        <div className="rule" style={{ display: "grid", gridTemplateColumns: "repeat(4, minmax(0, 1fr))" }}>
          {stages.map((t, i) => (
            <div key={t} className="stack" style={{ padding: "12px 12px 0 0", borderTop: `4px solid ${i <= idx ? "var(--color-text)" : "var(--dw-tint)"}`, marginTop: -3, gap: 2 }}>
              <span className="xs mute">0{i + 1}</span>
              <strong style={{ fontSize: 14, color: i <= idx ? "var(--color-text)" : "var(--dw-mute)" }}>{t}</strong>
            </div>
          ))}
        </div>
      </div>
      <ExitClaim />
      {!p ? (
        <div className="skel" style={{ height: 260 }} />
      ) : current ? (
        <Mine p={p} id={current.id} />
      ) : (
        <Register p={p} />
      )}
    </>
  );
}

function Mine({ p, id }: { p: Snapshot; id: number }) {
  const s = p.sleeves[id];
  const req = p.config.probationEpochs;
  const prob = s.status === "Probation";
  const passing = probationPasses(s.probe.cumVirtualWad, s.probe.cumPassiveWad);
  return (
    <section className="stack" style={{ gap: 18 }}>
      <div className="between" style={{ alignItems: "flex-end" }}>
        <div className="stack" style={{ gap: 4 }}>
          <h6 className="mute">
            Your sleeve #{s.id} · {s.info.name} · strategy {short(s.raw.strategy)}
          </h6>
          <h2>{prob ? `Probation: epoch ${s.probe.epochs} of ${req}` : "Live: competing for capital"}</h2>
        </div>
        <StatusTag s={s} />
      </div>
      <p className="small" style={{ maxWidth: "70ch" }}>
        {prob
          ? `A dust position paper-trades your strategy in the live pool. ${s.probe.epochs >= req ? "" : `${req - s.probe.epochs} more scored epochs before promotion is possible. `}${s.probe.epochs ? (passing ? "Right now you are ahead of the benchmark after the 20% haircut." : "Right now you are behind the benchmark after the 20% haircut.") : "No epoch scored yet."}`
          : "The allocator moves weight toward you while your epochs beat holding. You can vote on the swap fee, claim vested fees and request an exit from your sleeve page."}
      </p>
      <Link className="btn btn-primary btn-left" href={`/app/curator/${s.id}`} style={{ alignSelf: "flex-start" }}>
        Open your sleeve and console →
      </Link>
    </section>
  );
}

function Register({ p }: { p: Snapshot }) {
  const w = useWallet();
  const user = useUser(w.address);
  const [strategy, setStrategy] = useState("");
  const [stakeS, setStake] = useState("");
  const [feeS, setFee] = useState("10");
  const t = useTx();
  const minStake = (p.state.totalShares * BigInt(p.config.minStakeBps) + 9_999n) / 10_000n;
  const stake = (() => {
    try {
      return stakeS ? parseUnits(stakeS.replace(/,/g, "") as `${number}`, SHARE_DECIMALS) : 0n;
    } catch {
      return -1n;
    }
  })();
  const feePct = Number(feeS);
  const feeBps = Math.round(feePct * 100);
  const addrOk = isAddress(strategy);
  const probing = useQuery({
    queryKey: ["probe-strategy", strategy, p.block.toString()],
    enabled: addrOk,
    placeholderData: (prev, q) => (q && q.queryKey[1] === strategy ? prev : undefined),
    queryFn: async () => {
      const code = await publicClient.getCode({ address: strategy as Address });
      if (!code || code === "0x") return { ok: false as const, why: "No contract at this address on Unichain Sepolia." };
      const oracleTick = tickOf(p.oracleSqrt ?? p.poolSqrt);
      try {
        const r = await publicClient.readContract({ address: strategy as Address, abi: strategyAbi, functionName: "proposeRanges", args: [POOL_ID, oracleTick, p.poolTick, POOL_KEY.tickSpacing] });
        return { ok: true as const, r };
      } catch {
        return { ok: false as const, why: "It does not answer IDarwinStrategy.proposeRanges." };
      }
    },
  });
  const slotsFull = p.state.probationCount >= p.config.maxProbation;
  const reallocating = p.state.phase !== 0;
  const shares = user.data?.shares ?? 0n;
  const stakeOk = stake >= minStake && stake <= shares && stake > 0n;
  const feeOk = Number.isFinite(feePct) && feeBps >= 0 && feeBps <= 2000;
  const ready = addrOk && probing.data?.ok && stakeOk && feeOk && !slotsFull && !reallocating;
  const busy = t.status === "wallet" || t.status === "confirming";
  const ref = Object.entries(STRATEGIES).filter(([, s]) => s.name !== "Signed Range Agent" && s.name !== "Passive Benchmark");
  const range = (a: number, b: number) => `${num(priceFromTick(a), 0)}–${num(priceFromTick(b), 0)}`;

  return (
    <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(min(100%, 420px), 1fr))", gap: 48, alignItems: "start" }}>
      <section className="stack" style={{ gap: 18, maxWidth: 600 }}>
        <div className="field">
          <label>
            <span>Strategy contract address</span>
            <span>implements IDarwinStrategy</span>
          </label>
          <input className="input mono" placeholder="0x…" value={strategy} onChange={(e) => setStrategy(e.target.value.trim())} spellCheck={false} aria-label="Strategy contract address" />
          <div className="row wrapflex xs" style={{ gap: 8 }}>
            <span className="mute">Try a deployed reference strategy:</span>
            {ref.map(([a, s]) => (
              <button key={a} className="linkbtn" onClick={() => setStrategy(a)}>
                {s.name}
              </button>
            ))}
          </div>
          {addrOk && (
            <div className="xs">
              {probing.isLoading
                ? "Checking the contract…"
                : probing.data?.ok
                  ? `✓ Answers proposeRanges at the live price: base ${range(probing.data.r.baseLower, probing.data.r.baseUpper)}${probing.data.r.limitLower !== probing.data.r.limitUpper ? `, limit ${range(probing.data.r.limitLower, probing.data.r.limitUpper)}` : ""}. The hook enforces width, offset and value guardrails on every placement.`
                  : <span className="neg">✗ {probing.data?.why}</span>}
            </div>
          )}
          {strategy && !addrOk && <div className="xs neg">Not an address.</div>}
        </div>
        <div className="field">
          <label>
            <span>Stake (vault shares)</span>
            <span>
              You hold {units(shares, SHARE_DECIMALS, 2)} · minimum {units(minStake, SHARE_DECIMALS, 2)} ({p.config.minStakeBps / 100}% of supply) ·{" "}
              <button className="linkbtn" onClick={() => setStake(formatUnits(minStake, SHARE_DECIMALS))}>
                use minimum
              </button>
            </span>
          </label>
          <input className="input" inputMode="decimal" placeholder={units(minStake, SHARE_DECIMALS, 2)} value={stakeS} onChange={(e) => setStake(e.target.value)} aria-label="Stake in shares" />
          <div className="xs mute">
            Locked while registered; returned through a 7-day exit timelock. Your sleeve&apos;s capital is capped at {p.config.capacityMultiple}× your stake.
          </div>
          {stake > shares && <div className="xs neg">More than you hold.</div>}
          {stake > 0n && stake < minStake && <div className="xs neg">Below the minimum.</div>}
        </div>
        <div className="field">
          <label>
            <span>Performance fee (%)</span>
            <span>cap 20%</span>
          </label>
          <input className="input" inputMode="decimal" value={feeS} onChange={(e) => setFee(e.target.value)} aria-label="Performance fee in percent" />
          <div className="xs mute">Charged on excess return above your high-water mark only. Minted into escrow, vested over 24 epochs, burned by later losses.</div>
          {!feeOk && <div className="xs neg">Between 0 and 20%.</div>}
        </div>
        {slotsFull && <div className="small neg">All {p.config.maxProbation} probation slots are taken right now.</div>}
        {reallocating && <div className="small neg">The vault is reallocating this epoch&apos;s capital. Registration reopens when it finishes, usually within a minute.</div>}
        <TxNote t={t} ok="Registered. Your sleeve starts paper-trading at the next reallocation." />
        {!w.address ? (
          <WalletButton />
        ) : (
          <button className="btn btn-primary btn-block" disabled={busy || (!w.wrongChain && !ready)} onClick={() => (w.wrongChain ? w.switchChain() : t.run({ address: D.hook, abi: darwinHookAbi as Abi, functionName: "registerSleeve", args: [POOL_KEY, strategy as Address, feeBps, stake] }))}>
            {busy ? "Confirm in wallet…" : w.wrongChain ? "Switch to Unichain Sepolia" : "Register and start probation"}
          </button>
        )}
      </section>
      <aside className="surface stack small" style={{ padding: 20, gap: 12 }}>
        <h4>What happens next</h4>
        {[
          "A dust position paper-trades your strategy in the live pool: real fee growth, scored on a virtual position, no depositor capital at risk.",
          `Each epoch it is scored against the passive benchmark over the same tape. After ${p.config.probationEpochs} epochs with no faults, a 20% haircut score that beats the benchmark promotes you.`,
          "Live, you compete for capital: a no-regret allocator moves weight toward sleeves that beat holding, and away from those that don't.",
          `Never promoted after ${p.config.probationEpochs * 2} epochs, or 3 strategy faults: retired, stake returned after the timelock.`,
        ].map((r, i) => (
          <div key={i} className="row" style={{ gap: 12, borderTop: "1px solid var(--dw-line)", paddingTop: 10, alignItems: "flex-start" }}>
            <strong className="accent">0{i + 1}</strong>
            <span>{r}</span>
          </div>
        ))}
        <span className="xs mute">
          No shares yet? <Link href="/app/vault">Deposit first →</Link> · Writing a strategy: implement <code>proposeRanges(poolId, oracleTick, poolTick, tickSpacing)</code> returning a base range and an optional one-sided limit range.
        </span>
      </aside>
    </div>
  );
}
