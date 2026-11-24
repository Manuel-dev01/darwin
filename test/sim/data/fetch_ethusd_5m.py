#!/usr/bin/env python3
"""Export ETH-USD 5-minute candle closes from the Coinbase Exchange public API.

Usage:
    python test/sim/data/fetch_ethusd_5m.py test/sim/data/ethusd_5m.csv [--days 30]

Output CSV: header `timestamp,close`, one row per 5-minute bucket in ascending
order. `timestamp` is the bucket start in unix seconds (UTC, multiple of 300);
`close` is the close price string exactly as returned by the API. Buckets with
no trades (absent from the API response) are forward-filled with the previous
close. Only completed buckets are exported (the in-progress bucket is skipped).

Standard library only. No API key required.
"""

import argparse
import csv
import http.client
import json
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone

API = "https://api.exchange.coinbase.com/products/ETH-USD/candles"
GRANULARITY = 300  # seconds
MAX_CANDLES = 300  # per request (API limit)
USER_AGENT = "python-urllib"
SLEEP_S = 0.4


def iso(ts):
    return datetime.fromtimestamp(ts, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def fetch_window(start_ts, end_ts, retries=6):
    url = f"{API}?granularity={GRANULARITY}&start={iso(start_ts)}&end={iso(end_ts)}"
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "application/json"})
    delay = 2.0
    for attempt in range(retries):
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                # parse_float=str keeps the close price text exactly as returned
                return json.loads(resp.read().decode("utf-8"), parse_float=str, parse_int=str)
        except urllib.error.HTTPError as e:
            if e.code in (429, 500, 502, 503, 504) and attempt < retries - 1:
                time.sleep(delay)
                delay *= 2
                continue
            raise
        except (urllib.error.URLError, http.client.HTTPException, OSError):
            if attempt < retries - 1:
                time.sleep(delay)
                delay *= 2
                continue
            raise
    raise RuntimeError("unreachable")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("output", help="path of the CSV to write")
    ap.add_argument("--days", type=int, default=30, help="number of days to export (default 30)")
    ap.add_argument("--end", type=int, default=0, help="last bucket start to export, unix seconds (default: latest)")
    args = ap.parse_args()

    now = int(time.time())
    # start of the last *completed* bucket
    last_bucket = args.end or (now // GRANULARITY) * GRANULARITY - GRANULARITY
    first_bucket = last_bucket - (args.days * 86400 // GRANULARITY - 1) * GRANULARITY

    closes = {}  # bucket start -> close string
    window_end = last_bucket
    requests = 0
    while window_end >= first_bucket:
        window_start = max(first_bucket, window_end - (MAX_CANDLES - 1) * GRANULARITY)
        rows = fetch_window(window_start, window_end)
        requests += 1
        if not isinstance(rows, list):
            raise RuntimeError(f"unexpected response: {rows!r}")
        for row in rows:
            # [time, low, high, open, close, volume]
            ts = int(row[0])
            if first_bucket <= ts <= last_bucket and ts % GRANULARITY == 0:
                closes[ts] = str(row[4])
        window_end = window_start - GRANULARITY
        time.sleep(SLEEP_S)

    if not closes:
        sys.exit("no candles returned")

    present = sorted(closes)
    start = present[0]
    filled = 0
    out_rows = []
    prev = None
    for ts in range(start, last_bucket + 1, GRANULARITY):
        if ts in closes:
            prev = closes[ts]
        else:
            filled += 1
        out_rows.append((ts, prev))

    with open(args.output, "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(["timestamp", "close"])
        w.writerows(out_rows)

    print(f"requests:      {requests}")
    print(f"rows:          {len(out_rows)}")
    print(f"first:         {out_rows[0][0]} ({iso(out_rows[0][0])})")
    print(f"last:          {out_rows[-1][0]} ({iso(out_rows[-1][0])})")
    print(f"api candles:   {len(present)}")
    print(f"forward-filled:{filled}")
    if start != first_bucket:
        print(f"note: first returned candle {iso(start)} is after requested start {iso(first_bucket)}")
    print(f"fetched at:    {iso(now)}")


if __name__ == "__main__":
    main()
