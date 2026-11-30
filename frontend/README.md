# Darwin frontend

Live at **https://darwin-hook.vercel.app** (Unichain Sepolia, test tokens only). Every push to `main` deploys it
(Vercel Git integration, Root Directory `frontend`; `ETHERSCAN_API_KEY` is set in the Vercel project).

Next.js (App Router) + viem + three.js. Every number on screen is read from the live deployment on Unichain Sepolia, except the
replay, which is the recorded output of `test/sim/Replay.t.sol`.

| Route | What it shows |
|---|---|
| `/` | Scroll-driven 3D walk through the mechanism; the last chapter ranks the towers by the live weights |
| `/research` | The 30-day replay (scroll-driven), method and results, including where Darwin does not beat an equal split |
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
BASE_URL=https://darwin-hook.vercel.app node e2e/sweep.mjs   # browser sweep: every route, desktop + mobile
```

Regenerate the replay data (from `repo/`):

```bash
REPLAY=true RECORD=true NOISE_BPS=1000 CSV=test/sim/data/ethusd_5m_holdout.csv FOUNDRY_PROFILE=sim \
  forge test --match-path test/sim/Replay.t.sol --match-test test_bleederIsStarved -vv
pnpm --dir frontend replay
```

## Wallet flows, end to end

`e2e/wallet-flows.mjs` drives headless Chrome through every wallet flow on the real deployment. It injects an
EIP-1193 wallet that signs in Node with a throwaway test key. The flows are connect and switch network, mint, approve
and deposit, withdraw in kind, register a curator, fee vote and request exit. Each step is checked in the UI and
against the transaction receipt.

```bash
E2E_PRIVATE_KEY=0x… BASE_URL=https://darwin-hook.vercel.app node e2e/wallet-flows.mjs
```

The key needs a little Unichain Sepolia ETH (the full run used under 0.000003 ETH of gas). Screenshots and a JSON
report land in `e2e/out/`. Deposits are refused while the pool is more than 1% from Chainlink. When that happens, run
one flow-bot tick first.

Wallets: any injected EIP-1193 wallet (MetaMask, Rabby). The app offers to add or switch to Unichain Sepolia.
