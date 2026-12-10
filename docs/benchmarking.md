# Benchmarking: stock vs partitioned

Goal: show, with identical inputs, what partitioning buys (and costs) on a real mainnet database.

## What is measured, and why not just time

The two databases run on different machines, and a 20% faster CPU or disk matters less than how many pages a query has to
touch and how much of the cache that takes. So the primary metrics are **hardware-independent**, taken per execution from
`EXPLAIN (ANALYZE, BUFFERS)`:

| Metric | Meaning | Depends on |
|---|---|---|
| pages = shared hit + read | logical page accesses by the executor | data layout, indexes, bloat, plan |
| disk reads of the *first* run (`shared_read`) | pages not found in `shared_buffers`; indicative only on live systems | cache state, `shared_buffers`, other load |
| dirtied pages, temp blocks | write amplification, spills to disk (`work_mem`) | settings |
| tuples processed, relations/partition objects touched, subplans pruned | work and pruning effectiveness | plan |
| planning pages | catalog pages read while planning (grows with partition count) | partition count |
| storage footprint (`footprint.py`) | heap and index bytes per table, dead-tuple ratio | bloat, vacuum state |

Execution time is recorded as well but is only compared when you pass `--same-hardware` to `compare.py`.

**Live systems:** both databases are production pipelines that must not go down. The harness therefore never restarts,
reloads or flushes anything, runs only read-only sessions, and paces itself. Consequently there is no true cold start. The
first execution per parameter set is recorded separately: it is a rough indication of cache footprint for rarely used data
(use the old-data parameter cohort), while the logical page count is the reliable, cache-independent number.

## Method

1. **Two databases, same chain tip (or as close as possible).** Baseline: unpartitioned db-sync.
   Candidate: partitioned. Hardware may differ (hence the metrics above), but record both machines' settings: `env.json`
   stores PostgreSQL version, `schema_version`, `shared_buffers`, `work_mem`, `effective_cache_size`, `random_page_cost`, ...
2. **Sample parameters once**, on the baseline, and replay them against every target:
   `make bench-sample SOURCE='postgresql://...'` writes `bench/params.json`
   (addresses from a recent and an old cohort, stake addresses, tx hashes, metadata labels, windows).
3. **Run.** `make bench-run STOCK='postgresql://...' PART='postgresql://...'`.
   Per parameter set the targets run back to back; each runs `1 + --repeats` times of
   `EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)`; the first run is kept separately from the warm ones.
   Output: `bench/results/<run-id>/{env.json,results.jsonl}`.
4. **Compare.** `make bench-compare RUN=<run-id>` prints three tables: work done (pages, tuples, partitions), disk and cache
   (first-run reads), and time (informational).
5. **Footprint.** `make bench-footprint STOCK=... PART=...` compares heap/index sizes and dead-tuple ratios per table.

## Fairness: what must match between targets

`env.json` records PostgreSQL version and `schema_version`; `compare.py` prints a caveat when they differ.
Known instances (2026-12-09):

| Instance | role | db-sync schema_version | PostgreSQL |
|---|---|---|---|
| production (partitioned) | candidate | 15.50.6 | 18.7 |
| `bca3` (unpartitioned, db-sync 13.7.0.5, live, at chain tip) | baseline | 15.47.6 | 16.4 |

These differ on both axes. Schema 15.47 to 15.50 includes migration 2-0049 (`epoch` table replaced by `epoch_finalized` + views)
and 2-0050, and PostgreSQL 16 vs 18 has different planner and I/O behaviour. Page counts against `bca3` would therefore
mix partitioning with those differences. Options, best first: (1) restore a copy of the baseline (never migrate the live `bca3` for this), migrate it to 15.50.6
(db-sync does this on startup) and run it on PostgreSQL 18.7; (2) run the partitioned data on PG 16.4; (3) report the
differences prominently and restrict conclusions to workloads that do not touch changed objects.

## Workloads (`bench/workloads/*.sql`)

Each file declares `-- kind:` (`read`|`write`) and `-- params:` (names from `params.json`, used as psql `:'name'`).
All SQL targets the *stock* db-sync schema, so it runs unchanged on both databases; that measures what the
planner and the layout deliver. Partition-aware variants (using the range tables) can be added next to them.

| Workload | Why it matters |
|---|---|
| `list_addr_tx`, `list_staking_rewards`, `list_staking_tx` | production API query shapes |
| `recent_blocks_tx` | hot-window scan, expected big win |
| `addr_utxos_all_time`, `tx_metadata_by_key` | no partition key in the filter, shows pruning limits |
| `tx_by_hash` | worst case: every partition's hash index is probed. This is the cost of partitioning |
| `rollback_delete_tx_metadata` (write) | db-sync rollback path; only with `--write-target <label>` on a disposable copy |

## Rules of the road

- `bca3` is the live production pipeline: never name it with `--write-target`. Read workloads run in a read-only session
  with a pause between runs (`--pause-ms`) and a statement timeout (`--timeout-ms`); still run off-peak, ideally as a read-only role
  against a replica if one exists, and watch replication lag / sync lag while it runs.
- Read workloads still load the server; run off-peak, and state in the report whether the OS cache was warm.
- Pin settings that influence plans (`jit`, `work_mem`, `random_page_cost`, parallelism); `env.json` records them.
- Publish curated summaries in `docs/` (raw `results/` stays local).

## Not yet covered (plan.md phase 4)

Write-path/sync throughput with the range-table triggers (buffers dirtied per inserted block), `VACUUM`/`ANALYZE` and index-build time,
concurrent mixed load (pgbench), cache residency over a whole workload mix (`pg_buffercache` / `pg_stat_io` deltas on an idle copy:
how many buffers each table and partition occupies, eviction counts), exact bloat via `pgstattuple`.
