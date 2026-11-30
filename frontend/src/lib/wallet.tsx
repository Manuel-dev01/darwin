"use client";
import { createContext, useCallback, useContext, useEffect, useMemo, useState, type ReactNode } from "react";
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
  const [dismissed, setDismissed] = useState(false);
  const eth = typeof window !== "undefined" ? window.ethereum : undefined;

  useEffect(() => {
    setReady(true);
    if (!eth) return;
    const onAcc = (a: unknown) => setAddress((a as Address[])[0]);
    const onChain = (c: unknown) => setChainId(Number(c as string));
    eth.request({ method: "eth_accounts" }).then((a) => !dismissed && onAcc(a)).catch(() => {});
    eth.request({ method: "eth_chainId" }).then(onChain).catch(() => {});
    eth.on?.("accountsChanged", onAcc);
    eth.on?.("chainChanged", onChain);
    return () => {
      eth.removeListener?.("accountsChanged", onAcc);
      eth.removeListener?.("chainChanged", onChain);
    };
  }, [eth, dismissed]);

  const connect = useCallback(async () => {
    if (!eth) return;
    setConnecting(true);
    try {
      const a = (await eth.request({ method: "eth_requestAccounts" })) as Address[];
      setDismissed(false);
      setAddress(a[0]);
      setChainId(Number(await eth.request({ method: "eth_chainId" })));
    } finally {
      setConnecting(false);
    }
  }, [eth]);

  const switchChain = useCallback(async () => {
    if (!eth) return;
    const hex = "0x" + CHAIN_ID.toString(16);
    try {
      await eth.request({ method: "wallet_switchEthereumChain", params: [{ chainId: hex }] });
    } catch (e) {
      if ((e as { code?: number }).code !== 4902) throw e;
      await eth.request({
        method: "wallet_addEthereumChain",
        params: [{ chainId: hex, chainName: "Unichain Sepolia", nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 }, rpcUrls: [RPC_URL], blockExplorerUrls: [EXPLORER] }],
      });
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

/** Plain-language reasons for the hook's custom errors. */
const REASONS: Record<string, string> = {
  StaleOracle: "The Chainlink price is stale. Deposits and settlement wait for a fresh update; withdrawals stay open.",
  PriceDeviation: "The pool price is more than 1% away from Chainlink. Deposits wait until arbitrage closes the gap.",
  NotActive: "The vault is reallocating this epoch's capital. Deposits reopen when it finishes, usually within a minute.",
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
};

export function explain(e: unknown): string {
  if (e instanceof BaseError) {
    if (e.walk((x) => x instanceof UserRejectedRequestError)) return "You rejected the request in your wallet.";
    const rev = e.walk((x) => x instanceof ContractFunctionRevertedError) as ContractFunctionRevertedError | null;
    const name = rev?.data?.errorName;
    if (name) return REASONS[name] ?? `Reverted: ${name}`;
    return e.shortMessage;
  }
  return e instanceof Error ? e.message : String(e);
}

export type TxState = { status: "idle" | "wallet" | "confirming" | "success" | "reverted"; hash?: Hex; error?: string; block?: bigint };

/** Simulate, send, wait. Simulation first so a revert shows its decoded reason before the wallet opens. */
export function useTx() {
  const { wallet, address } = useWallet();
  const qc = useQueryClient();
  const [s, setS] = useState<TxState>({ status: "idle" });
  const run = useCallback(
    async (req: { address: Address; abi: Abi; functionName: string; args: readonly unknown[] }) => {
      if (!wallet || !address) return null;
      setS({ status: "wallet" });
      try {
        const { request } = await publicClient.simulateContract({ ...req, account: address } as never);
        const hash = await wallet.writeContract(request as never);
        setS({ status: "confirming", hash });
        const rc = await publicClient.waitForTransactionReceipt({ hash });
        const ok = rc.status === "success";
        setS({ status: ok ? "success" : "reverted", hash, block: rc.blockNumber, error: ok ? undefined : "The transaction reverted on-chain." });
        qc.invalidateQueries();
        return ok ? rc : null;
      } catch (e) {
        setS({ status: "reverted", error: explain(e) });
        return null;
      }
    },
    [wallet, address, qc],
  );
  return { ...s, run, reset: () => setS({ status: "idle" }) };
}
