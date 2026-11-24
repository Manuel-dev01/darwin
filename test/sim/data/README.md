# Replay price data

`ethusd_5m.csv` holds the ETH/USD price series that the replay simulation in `test/sim/` uses.

| Field | Value |
|---|---|
| Source | Coinbase Exchange public market-data API (no key needed) |
| Endpoint | `https://api.exchange.coinbase.com/products/ETH-USD/candles?granularity=300&start=<ISO8601>&end=<ISO8601>` |
| Product | `ETH-USD` |
| Granularity | 300 s (5-minute candles), close price only |
| Covered range (UTC, bucket start) | `2026-10-20T20:15:00Z` (`1792527300`) to `2026-11-19T20:10:00Z` (`1795119000`) |
| Rows | 8640 (30 days, contiguous) |
| Forward-filled gaps | 0 |
| Fetched | 2026-11-19 (20:19 UTC) |

## Format

```
timestamp,close
1792527300,2433.7
```

- `timestamp`: the start of the 5-minute bucket, in unix seconds (UTC). It is always a multiple of 300.
- `close`: the candle close in USD, copied exactly as the API returned it. The API omits trailing zeros, so `2433.7` means 2433.70.
- Rows are deduplicated, in ascending order, and spaced exactly 300 s apart. If a bucket has no trades, the API returns no candle for it. The script fills that row with the previous close and reports how many rows it filled.
- Only completed candles are exported. The bucket that was still in progress at fetch time is excluded.

## Regenerate

From the repo root (Python 3, standard library only):

```
python test/sim/data/fetch_ethusd_5m.py test/sim/data/ethusd_5m.csv
```

The script walks backwards from the last completed candle in windows of 300 candles. It waits 0.4 s between requests. Because it always fetches the most recent 30 days, a new run produces a different window. Use `--days N` to change the length and `--end <unix>` to end at a given bucket.

`ethusd_5m_holdout.csv` is the 30 days immediately before (`--end 1792527000`: 2026-09-20T20:15Z to 2026-10-20T20:10Z, 8640 rows,
no gaps, fetched 2026-11-24). It is the validation window in `RESULTS.md`.

## Terms

This is public market data from the Coinbase Exchange public API. It is included here only so that research and backtest results can be reproduced. It is not investment data and is not offered for any other use. Coinbase's API terms apply.
