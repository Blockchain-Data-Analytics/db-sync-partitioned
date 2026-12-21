# db-sync partitioned

> ## ⚠️ BETA
> **This project is in beta.** Interfaces, file layout and the behaviour of `partitionctl` can still change, and
> `apply` has not yet been tested on all db-sync versions. The SQL in `sql/reference/` is the working set from BCA's
> production mainnet instance, imported as-is; it is being turned into parameterised, resumable tooling.
> Do not run it against a database you care about yet. Try it on a restored copy first.

Tools to turn a stock [cardano-db-sync](https://github.com/IntersectMBO/cardano-db-sync) PostgreSQL
database into a **partitioned** one, and to check that the result is correct and indeed performs well.

## Why

On mainnet the big db-sync tables (`tx`, `tx_in`, `tx_out`, `ma_tx_out`, `tx_metadata`, `datum`,
`redeemer`, `reward`, `epoch_stake`, ...) grow to many GB (the largest to hundreds). Range partitioning keeps hot recent
data physically separate from cold history, makes maintenance cheaper, and lets the planner prune.
Pruning only works if queries can be expressed in the partition key, so a small trigger-maintained
relation table (`block_tx_ranges`, `tx_tx_in/out_ranges`) maps time windows and blocks to `tx.id` ranges.

The biggest tables in "mainnet" (as of 2026-12-18):

| schema | table name | total size | table size | index size |
|---|---|---|---|---|
| public | tx_out | 121 GB | 69 GB | 52 GB |
| public | ma_tx_out | 108 GB | 66 GB | 42 GB |
| public | reward | 103 GB | 34 GB | 69 GB |
| public | epoch_stake | 77 GB | 33 GB | 44 GB |
| public | datum | 44 GB | 40 GB | 4016 MB |
| public | tx_in | 42 GB | 20 GB | 21 GB |
| public | tx_metadata | 40 GB | 27 GB | 8700 MB |
| public | tx | 32 GB | 17 GB | 14 GB |
| public | redeemer | 10 GB | 7534 MB | 2844 MB |
| public | block | 6120 MB | 3044 MB | 3075 MB |
| public | collateral_tx_out | 5466 MB | 3926 MB | 979 MB |
| public | extra_key_witness | 4426 MB | 2802 MB | 1623 MB |
| public | reference_tx_in | 3634 MB | 2053 MB | 1580 MB |
| public | collateral_tx_in | 3017 MB | 1828 MB | 1188 MB |
| public | multi_asset | 2425 MB | 1406 MB | 1019 MB |
| public | stake_address | 2007 MB | 784 MB | 1223 MB |
| public | redeemer_data | 1875 MB | 1172 MB | 296 MB |
| public | ma_tx_mint | 1803 MB | 1115 MB | 688 MB |
| public | withdrawal | 1736 MB | 797 MB | 939 MB |

Design notes and the trade-offs considered: [docs/design-notes-partitioning.md](docs/design-notes-partitioning.md).

## What is here

| Path | Purpose |
|---|---|
| `tools/partitionctl` | CLI: `preflight` and `status` work today; `plan`, `apply`, `verify`, `maintain` are planned |
| `sql/reference/` | Imported production scripts per table (`*_p.sql`), range tables, trigger functions |
| `sql/examples/` | Example read queries (UTxOs of an address, staking rewards in a window); the rewards one uses `block_tx_ranges` |
| `sql/experimental/` | Drafts for tables that are not partitioned yet (`datum`) |
| `bench/` | A/B benchmark harness: stock vs partitioned database, same queries, same parameters |
| `compat/tested-versions.tsv` | Which db-sync releases / schema versions the tools were tested with |
| `docs/` | Partition scheme, design notes, benchmarking method, upgrade runbook |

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
