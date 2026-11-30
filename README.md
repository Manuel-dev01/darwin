# Darwin

> Curators compete on the same tape. The pool keeps score. Capital follows proven skill.

Darwin is a Uniswap v4 hook. Several curators each run a hook-owned liquidity "sleeve" inside one hook-exclusive pool.

- **Scoring.** Every epoch, each sleeve is marked to a Chainlink price and scored against its own HODL basket.
- **Allocation.** A no-regret allocator moves depositor capital toward the curators who have proven skill.
- **Claims-only.** Reallocation uses ERC-6909 claims only. ERC-20 tokens move only on deposit and withdraw.
- **Automation.** A Reactive Network contract drives the epochs.

**Status:** under active development for the UHI11 Hookathon. See [ARCHITECTURE.md](ARCHITECTURE.md) for how the contracts fit together; the test matrix lands here as the build progresses.

## Live on testnet

Unichain Sepolia (1301), all addresses in [deployments/1301.json](deployments/1301.json):

| Contract | Address |
|---|---|
| DarwinHook (flags `0x38C0`) | `0x9797C655b26F5Fe344F7119342bcABb6B89c38C0` |
| DarwinExtension | `0x6075029297dfCB7835d1a75f6a675D25014994da` |
| DarwinLens | `0x22cC2625370f849E30BF8812732Dc417FE087513` |
| ChainlinkOracleAdapter (ETH/USD, USDC/USD) | `0x86453aC89b5ad066de37152Aa25A020693CE48eb` |
| DarwinCallbackReceiver | `0x96F4cdfd1268cB86B9151c6Ec5c2cFA3958c07B4` |
| DarwinReactive (Reactive Lasna, 5318007) | `0x77D268ce650027b0c00afE0cc6923d342fC1ddDF` |

Every Unichain Sepolia contract above is source-verified on Uniscan
([DarwinHook](https://sepolia.uniscan.xyz/address/0x9797C655b26F5Fe344F7119342bcABb6B89c38C0#code)), along with the
linked libraries, the strategies and the test tokens.

The pool trades freely mintable test tokens (dWETH/dUSDC) at the live Chainlink price. Trading flow comes from our own
flow bot, since testnet pools have none.

Redeployed on 2026-11-26 with the allocator settings from the replay ([test/sim/RESULTS.md](test/sim/RESULTS.md)).

**Epoch 1 of the current deployment, settled by Reactive (2026-11-26):**

| Step | Transaction |
|---|---|
| A swap emits `EpochDue` (block 68873591) | [`0xd07faf9c…57ff`](https://sepolia.uniscan.xyz/tx/0xd07faf9cc3565a4c97904d38547111f394dceda9104539ad1080d192597657ff) |
| Callback: settle + first reallocation steps (2 blocks later) | [`0x74ba5505…a4eb`](https://sepolia.uniscan.xyz/tx/0x74ba55055ddeefa56f88754aa5f62f7228d7cb5a002ef01296c46ba804c8a4eb) |
| Callback: reallocation | [`0x1401ebe1…6d11`](https://sepolia.uniscan.xyz/tx/0x1401ebe1ab3877136a3af9e96c3605beb547066f2e1b717e5c79ef5579606d11) |
| Callback: reallocation done, epoch 2 starts | [`0x31901764…f9f2`](https://sepolia.uniscan.xyz/tx/0x31901764b84918a66669abacc8f0fbc989a0e8094f810fdcb7084b0e43c7f9f2) |

All three callbacks come from the Reactive relayer through the callback proxy, and none contains an ERC-20 `Transfer`.

**First epoch settled by Reactive, with no manual call (first deployment, hook `0xb765…38c0`, 2026-11-24):**

| Step | Transaction |
|---|---|
| A swap emits `EpochDue` | [`0xe8070c68…3472`](https://sepolia.uniscan.xyz/tx/0xe8070c68523ff6c302352ff3d3886affa9e56e4f79796b3a81d1decb5d593472) |
| The RSC reacts on Lasna | `0x9eb1109148fde821d5f3fefe4e4b20ab3b92665e9543761c4729034f243de850` |
| Callback: settle + first reallocation steps (7 blocks later) | [`0x8acf77ee…d86b`](https://sepolia.uniscan.xyz/tx/0x8acf77ee9f664734bc877c64a4becdb266d4047e08df2f6b000680fab710d86b) |
| Callback: reallocation | [`0x986ac4c6…f612`](https://sepolia.uniscan.xyz/tx/0x986ac4c6f5f7a184fabe6f2fd08a0f0ea8d66f4df24d408bbf043ccc85eff612) |
| Callback: reallocation done, epoch 2 starts | [`0xf170c6a2…4fa6`](https://sepolia.uniscan.xyz/tx/0xf170c6a280f218cd8afa7efa5ed54dedac0c178248005e2bd6f1d94dff204fa6) |

None of the three callbacks contains an ERC-20 `Transfer` of either pool token: capital moved entirely in ERC-6909 claims.

## Build and test

```bash
forge install            # or: git submodule update --init --recursive
forge build --sizes
forge test -vvv
```

Coverage of `src/` (all 29 files, including the via-IR hook and libraries): **97.5% lines, 96.5% statements, 89.2%
branches, 100% functions.** Gas-budget tests are left out of the coverage run because instrumentation inflates gas; they
run in the normal suite.

```bash
forge coverage --ir-minimum --report summary --no-match-path "test/{fork,sim}/*" \
  --no-match-contract Invariant --no-match-test "gas|fullPoolEpochFitsCallbackGas"
```

## Frontend

**Live: https://darwin-hook.vercel.app**

`frontend/` is the web app: landing page, research page with the 30-day replay, and the app (overview, leaderboard,
curator pages, epoch feed, vault, curator onboarding), all reading the live deployment. Every wallet flow is tested end to end against the
hosted app ([frontend/e2e](frontend/e2e/wallet-flows.mjs)). See [frontend/README.md](frontend/README.md).

```bash
pnpm --dir frontend install
pnpm --dir frontend dev
```

## Stack

| Layer | Choice |
|---|---|
| Compiler | Foundry, solc 0.8.30, EVM Cancun |
| Scaffold | [uniswapfoundation/v4-template](https://github.com/uniswapfoundation/v4-template) |
| Hook base | OpenZeppelin [uniswap-hooks](https://github.com/OpenZeppelin/uniswap-hooks) (`BaseHook`, `CurrencySettler`) |
| Libraries | Solady, Reactive-Network `reactive-lib` |
| Price feed interface | Vendored Chainlink `AggregatorV3Interface` |

## License

MIT
