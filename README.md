# db-sync-partitioned

Tools to turn a stock [cardano-db-sync](https://github.com/IntersectMBO/cardano-db-sync) PostgreSQL
database into a **partitioned** one, and to check that the result is correct and faster.

> **Status: work in progress.** The SQL in `sql/reference/` is the working set from BCA's production
> mainnet instance, imported as-is. It is being turned into parameterised, resumable tooling
> (see [plan.md](plan.md)). Do not run it against a database you care about yet.

## Why

On mainnet the big db-sync tables (`tx`, `tx_in`, `tx_out`, `ma_tx_out`, `tx_metadata`, `datum`,
`redeemer`, `reward`, `epoch_stake`, ...) grow to many GB (the largest to hundreds). Range partitioning keeps hot recent
data physically separate from cold history, makes maintenance cheaper, and lets the planner prune.
Pruning only works if queries can be expressed in the partition key, so a small trigger-maintained
relation table (`block_tx_ranges`, `tx_tx_in/out_ranges`) maps time windows and blocks to `tx.id` ranges.

Design notes and the trade-offs considered: [docs/design-notes-partitioning.md](docs/design-notes-partitioning.md).

## What is here

| Path | Purpose |
|---|---|
| `tools/partitionctl` | CLI: `preflight` and `status` work today; `plan`, `apply`, `verify`, `maintain` are planned |
| `sql/reference/` | Imported production scripts per table (`*_p.sql`), range tables, trigger functions |
| `sql/experimental/` | Drafts for tables that are not partitioned yet (`datum`) |
| `bench/` | A/B benchmark harness: stock vs partitioned database, same queries, same parameters |
| `compat/tested-versions.tsv` | Which db-sync releases / schema versions the tools were tested with |
| `docs/` | Partition scheme, design notes, benchmarking method, upgrade runbook |
| `plan.md` | Work plan |

## Compatibility

The tools only run against db-sync versions listed in [compat/tested-versions.tsv](compat/tested-versions.tsv);
`partitionctl preflight` checks this. Upgrading db-sync on a partitioned database needs care, see
[docs/upgrade-runbook.md](docs/upgrade-runbook.md).

## Quick start

```sh
export PGHOST=... PGDATABASE=cexplorer PGUSER=...   # passwords via ~/.pgpass
tools/partitionctl preflight
tools/partitionctl status
```

Benchmarks: see [docs/benchmarking.md](docs/benchmarking.md).

## License

Apache-2.0, see [LICENSE](LICENSE) and [NOTICE](NOTICE). Not affiliated with IntersectMBO or Input Output Global.
Maintained by [Blockchain Applied](https://blockchain-applied.com) (SBC Lab AG).
