# Darwin frontend

Next.js (App Router) + viem. Every number on screen is read from the live deployment on Unichain Sepolia, except the
replay, which is the recorded output of `test/sim/Replay.t.sol`.

| Route | What it shows |
|---|---|
| `/` | Mechanism in four steps, the 30-day replay (scroll-driven), live proof strip with tx links |
| `/research` | Replay method and results, including where Darwin does not beat an equal split |
| `/app` | Pool overview: epoch status, NAV, share price, fee, oracle, buffer, allocation, last settlement |
| `/app/leaderboard` | Every sleeve with the benchmark pinned: weight, capital, alpha, faults, fee, stake, trend |
| `/app/curator/[id]` | Ranges vs. price, alpha per epoch, weight history, fee escrow, fee vote, curator console |
| `/app/epochs` | Settlement feed: weight moves, per-sleeve returns, callback txs, claims-only and Reactive checks |
| `/app/vault` | Deposit (any mix), withdraw (in kind, always open), mint test tokens |
| `/app/curate` | Register a strategy, stake, set the fee; probation tracker once registered |

## Data

- **Live state:** the browser reads `DarwinLens`, the oracle adapter, StateView and the hook directly over the public RPC.
- **History:** `/api/events` returns the hook's decoded events. The public RPC caps `eth_getLogs` at 1,000 blocks, so the
  route uses the Etherscan v2 logs API when `ETHERSCAN_API_KEY` is set on the server, and otherwise scans the last ~14
  hours. For each settlement callback it fetches the receipt and checks that the transaction came through Reactive's
  callback proxy and contains no ERC-20 `Transfer` of either pool token.
- **Replay:** `src/data/replay.json`, compacted from `out/replay_bleeder.json` by `pnpm replay`.
- **ABIs:** `src/abi/generated.ts`, built from the Foundry artifacts by `pnpm abi`. The hook ABI merges `DarwinHook`,
  `DarwinExtension` and every library error so reverts decode to a reason.

## Run

```bash
pnpm install
cp .env.example .env.local   # optional: ETHERSCAN_API_KEY for full event history
pnpm dev                     # http://localhost:3000
pnpm test                    # unit tests (math, event derivation, error decoding)
pnpm typecheck && pnpm build
```

Regenerate the replay data (from `repo/`):

```bash
REPLAY=true RECORD=true NOISE_BPS=1000 CSV=test/sim/data/ethusd_5m_holdout.csv FOUNDRY_PROFILE=sim \
  forge test --match-path test/sim/Replay.t.sol --match-test test_bleederIsStarved -vv
pnpm --dir frontend replay
```

Wallets: any injected EIP-1193 wallet (MetaMask, Rabby). The app offers to add or switch to Unichain Sepolia.
