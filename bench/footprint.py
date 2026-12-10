#!/usr/bin/env python3
"""Storage footprint and bloat indicators per table and index, summed over partitions.

    ./footprint.py --target stock=postgresql://... --target part=postgresql://... [--top 25]

Bytes on disk are what has to be cached and read: smaller/denser tables and indexes mean fewer pages per query.
Read-only and cheap (catalog and statistics views only), safe on live databases.  The dead-tuple ratio comes from
pg_stat_user_tables (autovacuum statistics, an indicator, not a measurement; use pgstattuple on a copy for exact bloat).
"""
import argparse
import json

from pgutil import query_rows

TABLES_SQL = """
WITH leaf AS (
  SELECT c.oid, COALESCE((SELECT i.inhparent FROM pg_inherits i WHERE i.inhrelid = c.oid), c.oid) AS parent_oid,
         c.relispartition
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public' AND c.relkind = 'r')
SELECT p.relname, sum(pg_relation_size(l.oid)), sum(pg_indexes_size(l.oid)),
       coalesce(sum(s.n_live_tup), 0), coalesce(sum(s.n_dead_tup), 0), count(*) FILTER (WHERE l.relispartition)
FROM leaf l JOIN pg_class p ON p.oid = l.parent_oid LEFT JOIN pg_stat_user_tables s ON s.relid = l.oid
GROUP BY p.relname ORDER BY sum(pg_relation_size(l.oid)) + sum(pg_indexes_size(l.oid)) DESC;
"""

INDEXES_SQL = """
SELECT t.relname, pix.relname, sum(pg_relation_size(i.indexrelid))
FROM pg_index i
JOIN pg_class lt ON lt.oid = i.indrelid
JOIN pg_namespace n ON n.oid = lt.relnamespace AND n.nspname = 'public'
JOIN pg_class ix ON ix.oid = i.indexrelid
LEFT JOIN pg_inherits ti ON ti.inhrelid = lt.oid
JOIN pg_class t ON t.oid = COALESCE(ti.inhparent, lt.oid)
LEFT JOIN pg_inherits ii ON ii.inhrelid = ix.oid
JOIN pg_class pix ON pix.oid = COALESCE(ii.inhparent, ix.oid)
GROUP BY t.relname, pix.relname ORDER BY 3 DESC;
"""


def gib(n):
    return f"{int(n) / 2**30:,.1f}"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--target", action="append", required=True, metavar="LABEL=DSN")
    ap.add_argument("--top", type=int, default=25)
    ap.add_argument("--json", metavar="FILE", help="also write the raw numbers")
    args = ap.parse_args()
    targets = dict(t.split("=", 1) for t in args.target)

    tables, indexes = {}, {}
    for label, dsn in targets.items():
        tables[label] = {r[0]: r[1:] for r in query_rows(dsn, TABLES_SQL)}
        indexes[label] = {(r[0], r[1]): int(r[2]) for r in query_rows(dsn, INDEXES_SQL)}

    labels = list(targets)
    names = sorted({n for t in tables.values() for n in t},
                   key=lambda n: -max(int(t[n][0]) + int(t[n][1]) for t in tables.values() if n in t))[:args.top]
    print("### Tables: heap + indexes (GiB), dead-tuple ratio, partitions\n")
    print("| table | " + " | ".join(f"{l} heap | {l} idx | {l} dead % | {l} parts" for l in labels) + " |")
    print("|---|" + "---:|" * (4 * len(labels)))
    for n in names:
        cells = []
        for l in labels:
            row = tables[l].get(n)
            if not row:
                cells += ["-"] * 4
                continue
            heap, idx, live, dead, parts = (int(x) for x in row)
            cells += [gib(heap), gib(idx), f"{100 * dead / max(live + dead, 1):.1f}", str(parts)]
        print(f"| {n} | " + " | ".join(cells) + " |")

    print("\n### Largest indexes (GiB, summed over partitions)\n")
    print("| table.index | " + " | ".join(labels) + " |")
    print("|---|" + "---:|" * len(labels))
    keys = sorted({k for ix in indexes.values() for k in ix}, key=lambda k: -max(ix.get(k, 0) for ix in indexes.values()))
    for k in keys[:args.top]:
        print(f"| {k[0]}.{k[1]} | " + " | ".join(gib(indexes[l][k]) if k in indexes[l] else "-" for l in labels) + " |")

    if args.json:
        json.dump({"tables": tables, "indexes": {l: {f"{a}.{b}": v for (a, b), v in ix.items()} for l, ix in indexes.items()}},
                  open(args.json, "w"), indent=1)


if __name__ == "__main__":
    main()
