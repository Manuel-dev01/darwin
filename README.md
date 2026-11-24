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
| DarwinHook (flags `0x38C0`) | `0xb765fd346a3f167F920C88Cf9FBeC77DeeF138c0` |
| DarwinExtension | `0x6934379C181e9802628bF188C2573A9E8584B964` |
| DarwinLens | `0x8aCf0058B036Be65C4E3F07F4D2D88C8F7bD3c6E` |
| ChainlinkOracleAdapter (ETH/USD, USDC/USD) | `0x02Ed88FCf96Ab74507f33D24Cce75233BF7519b8` |
| DarwinCallbackReceiver | `0x22576460C7B8F3C59A157ce01C81Aa92061b8Ab9` |
| DarwinReactive (Reactive Lasna, 5318007) | `0xE675950793de5cb3364398be43CecEFC83393353` |

The pool trades freely mintable test tokens (dWETH/dUSDC) at the live Chainlink price. Trading flow comes from our own
flow bot, since testnet pools have none.

**First epoch settled by Reactive, with no manual call (2026-11-24):**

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
