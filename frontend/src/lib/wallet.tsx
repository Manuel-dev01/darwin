"use client";
import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import {
  BaseError,
  ContractFunctionRevertedError,
  createWalletClient,
  custom,
  UserRejectedRequestError,
  type Abi,
  type Address,
  type Hex,
  type WalletClient,
} from "viem";
import { useQueryClient } from "@tanstack/react-query";
import { publicClient, unichainSepolia } from "./chain";
import { CHAIN_ID, EXPLORER, RPC_URL } from "./deployment";

type Eip1193 = { request(a: { method: string; params?: unknown[] }): Promise<unknown>; on?(e: string, f: (...a: unknown[]) => void): void; removeListener?(e: string, f: (...a: unknown[]) => void): void };
declare global {
  interface Window {
    ethereum?: Eip1193;
  }
}

type Ctx = {
  ready: boolean;
  hasProvider: boolean;
  address?: Address;
  chainId?: number;
  wrongChain: boolean;
  connecting: boolean;
  error?: string; // last connect / switch-network failure, in plain language
  clearError(): void;
  wallet?: WalletClient;
  connect(): Promise<void>;
  disconnect(): void;
  switchChain(): Promise<void>;
};

const WalletContext = createContext<Ctx | null>(null);

export function WalletProvider({ children }: { children: ReactNode }) {
  const [ready, setReady] = useState(false);
  const [address, setAddress] = useState<Address>();
  const [chainId, setChainId] = useState<number>();
  const [connecting, setConnecting] = useState(false);
  const [error, setError] = useState<string>();
  const dismissed = useRef(false);
  const eth = typeof window !== "undefined" ? window.ethereum : undefined;
  const setDismissed = (v: boolean) => {
    dismissed.current = v;
    try {
      if (v) localStorage.setItem("darwin-disconnected", "1");
      else localStorage.removeItem("darwin-disconnected");
    } catch {}
  };

  useEffect(() => {
    setReady(true);
    try {
      dismissed.current = localStorage.getItem("darwin-disconnected") === "1";
    } catch {}
    if (!eth) return;
    const onAcc = (a: unknown) => setAddress(dismissed.current ? undefined : (a as Address[])[0]);
    const onChain = (c: unknown) => setChainId(Number(c as string));
    eth.request({ method: "eth_accounts" }).then(onAcc).catch(() => {});
    eth.request({ method: "eth_chainId" }).then(onChain).catch(() => {});
    eth.on?.("accountsChanged", onAcc);
    eth.on?.("chainChanged", onChain);
    return () => {
      eth.removeListener?.("accountsChanged", onAcc);
      eth.removeListener?.("chainChanged", onChain);
    };
  }, [eth]);

  const connect = useCallback(async () => {
    if (!eth) return;
    setConnecting(true);
    setError(undefined);
    try {
      const a = (await eth.request({ method: "eth_requestAccounts" })) as Address[];
      setDismissed(false);
      setAddress(a[0]);
      setChainId(Number(await eth.request({ method: "eth_chainId" })));
    } catch (e) {
      setError(walletMessage(e, "connect"));
    } finally {
      setConnecting(false);
    }
  }, [eth]);

  const switchChain = useCallback(async () => {
    if (!eth) return;
    const hex = "0x" + CHAIN_ID.toString(16);
    setError(undefined);
    try {
      await eth.request({ method: "wallet_switchEthereumChain", params: [{ chainId: hex }] });
    } catch (e) {
      // unknown chain: 4902 at the top level (desktop) or nested in data.originalError (MetaMask Mobile)
      const c = e as { code?: number; data?: { originalError?: { code?: number } } };
      if (c.code !== 4902 && c.data?.originalError?.code !== 4902) return void setError(walletMessage(e, "switch"));
      try {
        await eth.request({
          method: "wallet_addEthereumChain",
          params: [{ chainId: hex, chainName: "Unichain Sepolia", nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 }, rpcUrls: [RPC_URL], blockExplorerUrls: [EXPLORER] }],
        });
      } catch (e2) {
        setError(walletMessage(e2, "switch"));
      }
    }
  }, [eth]);

  const wallet = useMemo(
    () => (eth && address ? createWalletClient({ account: address, chain: unichainSepolia, transport: custom(eth) }) : undefined),
    [eth, address],
  );

  const value: Ctx = {
    ready,
    hasProvider: !!eth,
    address,
    chainId,
    wrongChain: !!address && chainId !== undefined && chainId !== CHAIN_ID,
    connecting,
    error,
    clearError: () => setError(undefined),
    wallet,
    connect,
    disconnect: () => (setAddress(undefined), setDismissed(true)),
    switchChain,
  };
  return <WalletContext.Provider value={value}>{children}</WalletContext.Provider>;
}

export function useWallet() {
  const c = useContext(WalletContext);
  if (!c) throw new Error("useWallet outside WalletProvider");
  return c;
}

function walletMessage(e: unknown, what: "connect" | "switch"): string {
  const code = (e as { code?: number })?.code;
  if (code === 4001) return what === "connect" ? "You declined the connection in your wallet." : "You declined the network switch in your wallet.";
  if (code === -32002) return "Your wallet already has a request open. Open the wallet to finish it.";
  return what === "connect" ? "The wallet did not connect. Open your wallet and try again." : "Couldn't switch the wallet to Unichain Sepolia. Add or select it in your wallet and try again.";
}

/** Plain-language reasons for the hook's custom errors. */
const REASONS: Record<string, string> = {
  StaleOracle: "The Chainlink price is stale. Deposits and settlement wait for a fresh update; withdrawals stay open.",
  PriceDeviation: "The pool price, or its 5-minute average, is too far from Chainlink (limit on the deposit form). Deposits wait until arbitrage closes the gap; withdrawals stay open.",
  NotActive: "The vault is reallocating this epoch's capital. Deposits and registrations reopen when it finishes, usually within a minute; withdrawals stay open.",
  Slippage: "The price moved between preview and execution. Refresh the amounts and try again.",
  ZeroAmount: "Enter an amount.",
  InsufficientShares: "You hold fewer shares than that.",
  StakeTooSmall: "The stake is below the registration minimum.",
  PerfFeeTooHigh: "The performance fee is above the 20% cap.",
  StrategyFailed: "The strategy contract did not answer proposeRanges correctly.",
  TooManySleeves: "Every curator slot is taken.",
  NotCurator: "Only this sleeve's curator can do that.",
  FeeOutOfBounds: "That fee is outside the allowed vote range.",
  PassiveExpert: "The passive benchmark cannot leave.",
  ExitLocked: "The exit timelock has not passed yet.",
  NothingToClaim: "Nothing to claim yet.",
  PoolNotInitialized: "The pool is not initialized.",
  NotLive: "That sleeve is not live or on probation any more.",
  UnknownSleeve: "There is no sleeve with that id.",
  ZeroStake: "Enter a stake.",
  RateLimited: "Too soon after the last update. Try again in a moment.",
  SafeERC20FailedOperation: "The token transfer failed: check your balance and approval.",
};

export function explain(e: unknown): string {
  if (e instanceof BaseError) {
    if (e.walk((x) => x instanceof UserRejectedRequestError)) return "You rejected the request in your wallet.";
    const rev = e.walk((x) => x instanceof ContractFunctionRevertedError) as ContractFunctionRevertedError | null;
    const name = rev?.data?.errorName;
    // solmate test tokens underflow (Panic 0x11) on a missing balance or allowance; a lagging RPC node can still
    // show the state from before your approval for a second or two
    if (name === "Panic") return "The token transfer failed: not enough balance or approval. If you just approved or minted, wait a few seconds and try again.";
    if (name === "Error") return rev?.reason ?? "The call reverted.";
    if (name) return REASONS[name] ?? `Reverted: ${name}`;
    return e.shortMessage;
  }
  return e instanceof Error ? e.message : String(e);
}

export type TxState = { status: "idle" | "wallet" | "confirming" | "success" | "reverted" | "unconfirmed"; hash?: Hex; error?: string; block?: bigint };

/** Simulate, send, wait. Simulation first so a revert shows its decoded reason before the wallet opens. */
export function useTx() {
  const { wallet, address } = useWallet();
  const qc = useQueryClient();
  const [s, setS] = useState<TxState>({ status: "idle" });
  const run = useCallback(
    async (req: { address: Address; abi: Abi; functionName: string; args: readonly unknown[] }) => {
      if (!wallet || !address) return null;
      setS({ status: "wallet" });
      let hash: Hex | undefined;
      try {
        const { request } = await publicClient.simulateContract({ ...req, account: address } as never);
        hash = await wallet.writeContract(request as never);
        setS({ status: "confirming", hash });
        let replaced: { reason: string } | undefined;
        const rc = await publicClient.waitForTransactionReceipt({ hash, timeout: 120_000, onReplaced: (r) => (replaced = r) });
        if (replaced && replaced.reason !== "repriced") {
          setS({ status: "reverted", hash, error: "The transaction was cancelled or replaced in your wallet, so it did not run." });
          return null;
        }
        const ok = rc.status === "success";
        setS({ status: ok ? "success" : "reverted", hash: rc.transactionHash, block: rc.blockNumber, error: ok ? undefined : "The transaction reverted on-chain." });
        // the public RPC is load-balanced and a node can lag a block or two: refresh now and again shortly after
        qc.invalidateQueries();
        setTimeout(() => qc.invalidateQueries(), 2_000);
        setTimeout(() => qc.invalidateQueries(), 6_000);
        return ok ? rc : null;
      } catch (e) {
        if (hash) {
          // broadcast, but the confirmation wait failed: keep the hash so nobody resends blindly
          setS({ status: "unconfirmed", hash, error: "Sent, but its confirmation has not come through yet. Check it on the explorer before trying again." });
          setTimeout(() => qc.invalidateQueries(), 2_000);
        } else setS({ status: "reverted", error: explain(e) });
        return null;
      }
    },
    [wallet, address, qc],
  );
  return { ...s, run, reset: () => setS({ status: "idle" }) };
}
