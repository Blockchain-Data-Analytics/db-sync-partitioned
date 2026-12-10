#!/usr/bin/env python3
"""Sample benchmark parameters (addresses, stake addresses, tx hashes, metadata labels)
from a db-sync database and write them to params.json.

Sample ONCE (on the unpartitioned instance) and replay the same file against every target,
so both sides see identical inputs.  Sampling uses TABLESAMPLE SYSTEM, which is cheap on
multi-GB tables but returns clustered rows; the percentage doubles until enough rows are found.
"""
import argparse
import json
import random

from pgutil import query_rows


def sample(dsn, table, column_expr, where, n, start_pct=0.0005):
    pct = start_pct
    while pct <= 50:
        sql = (f"SELECT DISTINCT {column_expr} FROM public.{table} TABLESAMPLE SYSTEM ({pct}) "
               f"WHERE {where} LIMIT {n * 3};")
        rows = [r[0] for r in query_rows(dsn, sql)]
        if len(rows) >= n:
            random.shuffle(rows)
            return rows[:n]
        pct *= 2
    raise SystemExit(f"could not sample {n} values from {table}.{column_expr}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--dsn", required=True, help="libpq connection string/URI of the SOURCE db-sync database")
    ap.add_argument("--n", type=int, default=20, help="samples per cohort (default 20)")
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--out", default="params.json")
    args = ap.parse_args()
    random.seed(args.seed)

    max_tx = int(query_rows(args.dsn, "SELECT max(id) FROM public.tx;")[0][0])
    recent, old = int(max_tx * 0.9), int(max_tx * 0.5)
    n = args.n

    params = {
        "meta": {"seed": args.seed, "max_tx_id": max_tx, "n": n},
        # recent cohort first, old cohort second: runner reports both mixed; split later if needed
        "address": (sample(args.dsn, "tx_out", "address", f"tx_id >= {recent}", n)
                    + sample(args.dsn, "tx_out", "address", f"tx_id < {old}", n)),
        "stake": sample(args.dsn, "stake_address", "view", "true", 2 * n),
        "txhash": (sample(args.dsn, "tx", "encode(hash,'hex')", f"id >= {recent}", n)
                   + sample(args.dsn, "tx", "encode(hash,'hex')", f"id < {old}", n)),
        "metakey": sample(args.dsn, "tx_metadata", "key::text", "true", n),
        "window": ["1 day", "7 days", "30 days", "90 days"],
        "rollback_from_tx_id": [str(max_tx - d) for d in (1_000, 10_000, 100_000)],
    }
    with open(args.out, "w") as fh:
        json.dump(params, fh, indent=1)
    print(f"wrote {args.out}: " + ", ".join(f"{k}={len(v)}" for k, v in params.items() if isinstance(v, list)))


if __name__ == "__main__":
    main()
