"use client";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { BaseError, ContractFunctionRevertedError } from "viem";
import { useState, type ReactNode } from "react";
import { WalletProvider } from "@/lib/wallet";

export function Providers({ children }: { children: ReactNode }) {
  const [qc] = useState(
    () =>
      new QueryClient({
        defaultOptions: {
          queries: {
            retry: (n, e) => n < 2 && !(e instanceof BaseError && e.walk((x) => x instanceof ContractFunctionRevertedError)),
            refetchOnWindowFocus: false,
          },
        },
      }),
  );
  return (
    <QueryClientProvider client={qc}>
      <WalletProvider>{children}</WalletProvider>
    </QueryClientProvider>
  );
}
