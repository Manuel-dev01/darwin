# Darwin

> Curators compete on the same tape. The pool keeps score. Capital follows proven skill.

Darwin is a Uniswap v4 hook. Several curators each run a hook-owned liquidity "sleeve" inside one hook-exclusive pool.

- **Scoring.** Every epoch, each sleeve is marked to a Chainlink price and scored against its own HODL basket.
- **Allocation.** A no-regret allocator moves depositor capital toward the curators who have proven skill.
- **Claims-only.** Reallocation uses ERC-6909 claims only. ERC-20 tokens move only on deposit and withdraw.
- **Automation.** A Reactive Network contract drives the epochs.

**Status:** under active development for the UHI11 Hookathon. See [ARCHITECTURE.md](ARCHITECTURE.md) for how the contracts fit together; the test matrix and deployed addresses land here as the build progresses.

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
