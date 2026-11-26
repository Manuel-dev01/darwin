# Replay results

30 days of 5-minute ETH/USD closes (Coinbase) through the real hook and PoolManager, one-hour epochs. The assumptions are
listed at the top of `Replay.t.sol` and were fixed before the first run. No gas costs are modelled.

```
REPLAY=true FOUNDRY_PROFILE=sim forge test --match-path test/sim/Replay.t.sol -vv
```

Parameters come from the environment: `ETA`, `RHO`, `FLOOR`, `NOISE_BPS` (daily noise volume, as a share of the vault),
`SEED`, `CSV`, `FROM`, `TO`.

## Method

- **Data.** `ethusd_5m.csv` (Oct 20 to Nov 19 2026, ETH -28%). Parameters were chosen on its first 20 days, but the default
  settings had already been run on all 30. `ethusd_5m_holdout.csv` (Sep 20 to Oct 20, ETH -7%) was fetched afterwards
  and run once, after the settings were frozen. Closes were checked against 149 Chainlink rounds: median gap 0.06%.
  `ethusd_5m_holdout2.csv` (Aug 20 to Sep 19 2026, ETH +8%) was fetched on Nov 26 to judge the drift fix (below), with
  the pass rule written down first.
- **Settings.** Old: eta 0.2, rho 10 bps, floor 5%. New: eta 3, rho 100 bps, floor 0.5%. A 16-point sweep of eta and rho at
  the old floor found nothing that convincingly beat equal weights. Two further settings were then derived from the cause
  (below) and tried on the training data; the new one is the second of those two.
- **Equal** is the same vault with eta 0.

## A losing curator (tight band, chases every move): final share of capital

| Data | Noise | Old | New |
|---|---|---|---|
| Training period, all 30 days | 10% | 19.2% | 10.2% |
| Training period, all 30 days | 50% | 17.2% | 7.1% |
| **Holdout** | 10% | 20.2% | **2.2%** |
| **Holdout** | 50% | 17.7% | **2.9%** |

Why the old settings failed: a 5% floor mixed in every hour erases the allocator's memory in about 20 epochs, and clipping
rewards at 10 bps truncates the rare, large losses that liquidity providers take.

## Depositor outcome: holdout, vault against HODL over 30 days (bps)

| Seed | Noise | Equal | Old | New |
|---|---|---|---|---|
| 1 | 10% | **230** | 186 | 190 |
| 2 | 10% | **200** | 184 | 182 |
| 1 | 50% | **648** | 601 | 574 |
| 2 | 50% | **625** | 588 | 532 |

With the losing curator present, the new settings also trail the old (10% noise: 65 against 84; 50%: 412 against 473).

## What this shows, and what it does not

- **Scoring is accurate.** On the first data set, summed scores match the vault's true markout at the reference price: 458
  against 483 bps for Darwin, 503 against 516 for equal weights, 700 against 697 for passive only. On the holdout they
  run 10 to 35 bps below it.
- **The allocator takes capital from a losing curator**, with the new settings, on data it was not tuned on.
- **It does not show that the allocator improves depositor returns.** Equal weights did better in all four holdout rows. At
  50% noise Darwin's weights beat equal weights on their own tape (313 against 246 bps), but concentrating capital in
  the best curator dilutes that curator's fees, and the gain is lost. At 10% noise there is no gain to lose.
- **Inventory drift dominates in a falling market.** Over the first 30 days the vault's average ETH share was about 80%, and
  it finished 486 bps behind HODL while scoring +458. Reallocation never swaps, so a sleeve converted to ETH keeps much of
  it idle. Per-epoch scores compare against the epoch-start basket and cannot see this.
- **Passive only finished at +538 bps in that period.** Noise volume here is fixed whatever the depth, which favours thin
  liquidity: a concentrated book earns the same fees and takes more adverse selection.

## Fix for inventory drift: tested, did not pass, ships off

`remainderWidth` (pool config, ticks) puts the leftover a sleeve's base cannot use into a one-sided range next to the pool
price whenever the strategy leaves its limit slot empty. Surplus token0 goes just above the price, surplus token1 just
below. A full-range base is left alone. Tests: `test/integration/Remainder.t.sol`; the invariant suite runs with it on.

The rule was written before any run on the new window, `ethusd_5m_holdout2.csv` (Aug 20 to Sep 19 2026, ETH +8%). The
width was chosen on the training data alone. It would be adopted only if, on the new window, Darwin against HODL improved
in at least 3 of 4 runs and the losing curator ended below 10% in both noise runs. **It met neither condition**, so it ships
with width 0.

Darwin against HODL, bps over 30 days (new allocator settings):

| Data | Noise | Seed | Off | Width 1200 |
|---|---|---|---|---|
| Training (ETH -28%) | 10% | 1 | -512 | **-125** |
| Training | 50% | 1 | -535 | **-92** |
| New window (ETH +8%) | 10% | 1 | **201** | 183 |
| New window | 10% | 2 | **196** | 189 |
| New window | 50% | 1 | 565 | **648** |
| New window | 50% | 2 | 578 | **646** |
| First holdout (ETH -7%) | 10% | 1 | **190** | 127 |
| First holdout | 50% | 1 | **574** | 492 |

It does what it was built for: the average ETH share in the falling month drops from 71-83% to 57-61%. That is worth
about 400 bps there. Elsewhere it costs about as much as it gains, because it sells into every rebound. It also weakens
the signal the allocator relies on. On training at 50% noise, the vault's markout against each epoch's starting basket
falls from +472 to +72 bps. On the two holdout windows, equal weights beat Darwin in 11 of these 12 runs, and the twelfth
went to Darwin by 1 bp. Darwin finished ahead of equal weights only at 10% noise on the training month, with or without
the fix.

## The new window, without the fix

| | Old settings | New settings | Equal |
|---|---|---|---|
| Losing curator's final share, 10% noise | 17.5% | **7.7%** | - |
| Losing curator's final share, 50% noise | 23.8% | 20.7% | - |
| Vault against HODL, 10% noise (bps) | 245 | 201 | **252** |
| Vault against HODL, 50% noise (bps) | 642 | 565 | **663** |

The new settings starve a losing curator better than the old ones in every window tested. On this window they still
miss the 10% target at high noise, and they cost depositor return compared with the old settings.

## Other scenarios

- **First 30 days, vault against HODL:** new -535, old -486, equal -372, passive only +538 bps.
- **Synthetic trend then range:** new 178, old 122, equal 174 bps over HODL; 716 epochs in 30 days (old settings).
- **Oracle outage, 2 hours:** settlement was refused 16 times and resumed by itself (70 epochs in 72 hours, old settings).
