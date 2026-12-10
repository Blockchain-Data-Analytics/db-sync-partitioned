# Evaluation: deterministic slot_no-based PKs for `block`/`tx` + partitioning

## Context

Currently `block.id` and `tx.id` are plain `bigserial` surrogate keys, assigned by Postgres on insert (`RETURNING id`). The proposal: replace them with deterministic values derived from chain position —
- `block.id := slot_no` (claim: fits in 32 bits, naturally unique, deletable on rollback)
- `tx.id := (slot_no << 32) | tx_index_in_block` (claim: unique per tx, fits in 64-bit bigint)

Goal behind the idea: partition `tx` (and `tx_in`/`tx_out`/`datum`/...) by slot-range "weeks" (~30240 blocks/week at one block/20s) so hot recent data and cold historical data are physically separated — better vacuum/analyze locality, cheaper maintenance, possible future archival of old partitions, and (as a side effect) app-computed ids would skip the `RETURNING id` round trip on insert.

This doc is a research-grounded evaluation, not yet an implementation plan — findings below should decide whether to pursue the literal PK swap, a lower-risk alternative, or neither.

## Math check

- **slot_no fits 32 bits: correct.** Shelley onward ticks 1 slot/sec; Byron ticked 1 slot/20s. Mainnet slot_no as of 2026 is roughly ~200M, unsigned 32-bit max is ~4.29B → comfortable for another ~100+ years at current rate.
- **Composite `(slot_no << 32) | tx_index` fits bigint: correct, but with a real ceiling.** Postgres `bigint` is *signed* 64-bit (max ~9.22e18). `slot_no << 32` only stays within that if `slot_no < 2^31` (~2.147B). At 1 slot/sec that threshold hits around **year 2088** (~62 years of Shelley-era slots from 2020). Not "forever," but not an near-term blocker either — worth stating explicitly rather than assuming unlimited headroom.
- **Partition-width arithmetic in the proposal is off.** "Expected block every 20s → 4320 blocks/day → 30240 blocks/week" is a *block-count* estimate, not a *slot_no range*. `slot_no` itself increments every second regardless of whether a block lands in that slot (~1 in 20 slots has a block, post-Shelley). A calendar week of `slot_no` range is **604,800**, not 30,240 — using 30,240 as the partition-boundary delta would produce partitions covering ~8.4 hours each, not 7 days (20x more partitions than intended). If pursued, partition bounds must be computed as `n * 604800` (Shelley-era slot rate), not block-count.

## Blocker: Byron EBBs break slot_no as a literal key

`insertABOBBoundary` (`cardano-db-sync/src/Cardano/DbSync/Era/Byron/Insert.hs:85`) explicitly sets `slot_no = NULL` for Epoch Boundary Blocks — comment: "No slotNo for a boundary block". Schema confirms `slot_no` is nullable (`schema/migration-2-0001-20211003.sql:15`) and **has no uniqueness constraint** today. Using raw `slot_no` as `block.id` requires inventing a synthetic value for every historical EBB (finite set, but must be gotten exactly right — any collision or NULL corrupts the migration and everything downstream that FKs to `block.id`).

## Blast radius if `id` semantics change

Mapped via FK graph + Haskell type usage:

- **`block.id`** referenced by: `block.previous_id` (self-referencing linked list — the whole chain structure), `tx.block_id`, `ada_pots.block_id`, `cost_model.block_id`, `epoch_param.block_id`, plus unenforced-but-typed `reverse_index.block_id`, `voting_anchor.block_id`.
- **`tx.id`** referenced by ~25 FK-enforced tables (`tx_out`, `tx_in`, `collateral_tx_in`/`_out`, `reference_tx_in`, `datum`, `redeemer`, `withdrawal`, `delegation`, `stake_registration`/`deregistration`, `pool_*`, `ma_tx_mint`, `tx_metadata`, `script`, ...) plus several unenforced-but-typed ones (`tx_cbor`, Conway governance tables).
- **Notable self-join pattern**: `tx_in`, `collateral_tx_in`, `reference_tx_in` each carry *two* FK columns into `tx.id` (`tx_in_id`, `tx_out_id`) — `tx_out_id` points at whichever transaction **originally created** the output being spent, which can be **years** earlier in the chain, not adjacent in slot range. This is the key problem for the partitioning payoff specifically: a `tx_in` row in this week's partition routinely references a `tx_out` row in a partition from years ago. Partition pruning helps queries scoped to a tx's *own* recency, but doesn't help — and isn't intended to help — this cross-reference.
- **Rollback/fork deletion is built entirely on surrogate-id cascades, not slot_no.** `Rollback.hs` resolves a rollback target to a `block.id`/`block_no`, then `deleteTablesAfterBlockId` (`cardano-db/src/Cardano/Db/Statement/Rollback.hs:112-205`) cascades via `id >= <minId>` lookups (`queryMinRefId`) across every downstream table. Encouragingly, `slot_no << 32 | tx_index` preserves strict monotonicity with chain order, same as the current bigserial — so `>=` cascade logic likely keeps working *conceptually*. But every `queryMinRefId`/sequence-assumption spot needs an audit, since some of that code may assume simple auto-increment semantics (e.g. sequence `nextval`/`last_value` inspection) rather than an arbitrary monotonic bigint.
- **`RETURNING id` pattern is used pervasively** (`Statement/Base.hs:57-65` insertBlock, `:1238-1245` insertTx, plus `InsertBulk.hs:113`) to get the new id and immediately reuse it in-memory for dependent inserts in the same sync step (`Era/Universal/Insert/Tx.hs:115-133`). A deterministic id *would* let the app compute ids without this round trip — a genuine potential win — but it does **not** remove the need for `Cache.hs`'s `cTxIds` FIFO cache (`~434-480`), since resolving a spent output still means mapping an arbitrary historical tx hash to its slot/index, which nothing except a DB/cache lookup can do.

## Recommendation

The literal PK swap is mathematically sound but high-risk/high-effort for the actual payoff: EBB special-casing, ~30 tables' worth of FK/Haskell-type churn, an audit of every rollback cascade path, and the cross-partition spent-output reference pattern limits how much partitioning actually buys you on the hottest join (`tx_in` → `tx_out`).

**Lower-risk path to the same partitioning goal:** partition `tx`/`tx_out`/`tx_in`/`datum` by `RANGE (id)` using the **existing bigserial `id`** — no redefinition of what `id` means. Since ids are already assigned in strictly increasing chain order, id-range partitions are just as effective at separating hot/recent from cold/historical data as slot-range partitions would be. This gets:
- Same maintenance/vacuum/pruning benefits.
- No EBB edge case (id keeps being assigned by Postgres as today).
- No FK/Haskell type changes anywhere — `RETURNING id` and `Id.BlockId`/`Id.TxId` usage unchanged.
- Rollback cascade logic (`id >=` walks) keeps working unmodified — partition pruning is a bonus there, not a rewrite.
- Zero change to the `tx_in`/`tx_out_id` cross-reference semantics — it's already fine, since Postgres FKs to a partitioned table (partitioned by its own PK) work transparently across partitions since PG12.

Tradeoff: partition boundaries land on "N million ids," not clean calendar weeks — irrelevant if the goal is operational (vacuum/maintenance locality), relevant only if you specifically wanted human-readable week-aligned partitions for archival/reporting purposes.

**If calendar-aligned partitions are actually required** (e.g. for archival-by-week semantics), a middle ground: keep `id` as-is for PK/FK purposes, but add a *generated, indexed* `slot_no`-range column or use `PARTITION BY RANGE (slot_no)` on `block` only (which has no downstream FK-partitioning complexity, since nothing else's PK depends on `block.id`'s physical partitioning), while leaving `tx` and everything downstream on id-based partitioning or unpartitioned. Still needs an EBB-handling decision for `block`, since `slot_no` is nullable there.

### `block` excluded here — being partitioned separately by `epoch_no` (2026-07-11)

`block` is out of the own-`id` list above; partitioning it by `epoch_no` instead, alongside `epoch_stake` (in prep) and `reward` (done). `epoch_no` turns out cleaner than either alternative considered earlier in this doc:

- **No EBB-null blocker**, unlike the original `slot_no`-as-PK idea — `insertABOBBoundary` sets `blockEpochNo = Just epochNo` even for Byron boundary blocks (`cardano-db-sync/src/Cardano/DbSync/Era/Byron/Insert.hs:83`). Only `slot_no`/`block_no` are null for EBBs; `epoch_no` always has a value.
- **No FK-ripple**, unlike the `tx_out`-by-`tx_id` case — checked every FK that used to reference `block.id`: `block_previous_id_fkey`, `tx_block_id_fkey`, `ada_pots_block_id_fkey`, `epoch_param_block_id_fkey` were all dropped (`migration-2-0025-20221020`), and `cost_model.block_id` was removed as a column entirely (`migration-2-0023-20221019`). Nothing enforces a real constraint against `block.id` anymore, so forcing `block`'s PK to composite `(id, epoch_no)` (required since Postgres partition keys must be part of any unique/PK constraint) doesn't ripple into any other table's schema.

Net: `epoch_no` partitioning on `block` avoids both blockers found earlier for the harder cases in this doc. Same reasoning likely extends cleanly to `epoch_stake`/`reward`, which are naturally epoch-keyed tables already.

## pg_partman on the tx* tables — mechanics and a key caveat

**What pg_partman does.** It's an extension that manages *native* (declarative) range partitioning lifecycle: pre-creates future partitions ahead of current max value (`p_premake`), runs on a schedule via `partman.run_maintenance_proc()` (needs `pg_cron` or an external scheduler calling it), and can retire old partitions (`p_retention` — detach or drop). It supports numeric/bigint range control columns, not just timestamps — exactly the `id`-based case here (`p_type := 'native'`, `p_control := 'id'`, `p_interval := '<width>'` as an integer string).

**Template table.** pg_partman applies a "template" table's indexes/constraints/grants to every partition it creates automatically — important here since `tx`/`tx_out` carry many indexes (per the earlier pg_stat_statements review); avoids manually re-adding the same index set to each new partition by hand, the way the `reward_p.sql` prototype's `DO` loop would require.

**Sizing the interval — from your own data.** From the pg_stat_statements sample (~2-3 days): 30553 `tx` inserts, 6673 `block` inserts. That's roughly ~10-15k tx/day and ~2.5k blocks/day. For ~1-2 week partitions: `tx` interval ≈ 100,000-200,000; `block` interval ≈ 20,000-40,000. Tune once real steady-state rates are known — premake must always stay ahead of actual insert rate or inserts start failing (or falling into the default catch-all partition, which should be monitored/alerted on, not relied on).

**The caveat that matters most for your stated reason ("joins on id everywhere"):** partitioning each table *independently* by its own `id` (as recommended above) gets you maintenance/vacuum locality, but **does not automatically speed up the `tx ⋈ tx_out ⋈ tx_in` joins**. Those joins go through `tx_id` (a *value* stored in `tx_out`/`tx_in`, not their own partition key `id`). Postgres can only skip scanning irrelevant partitions on both sides of a join ("partitionwise join," `enable_partitionwise_join`) when **both tables are partitioned on the actual join column with matching bounds** — i.e. `tx_out` would need to be `PARTITION BY RANGE (tx_id)`, not `RANGE (id)` of its own.

That reopens exactly the complication the recommendation above was trying to avoid: `tx_out.id` is itself referenced elsewhere (`ma_tx_out`, collateral tables) as an FK target, and Postgres requires any unique/PK constraint on a partitioned table to include the partition key — so partitioning `tx_out` by `tx_id` forces its PK to become composite `(id, tx_id)`, which ripples into every table that currently does `FOREIGN KEY (tx_out_id) REFERENCES tx_out(id)`.

**Bottom line:** pick one, don't conflate the two benefits —
- **Own-`id` partitioning** (simple, no FK changes) → buys vacuum/maintenance/archival locality only. The `tx`/`tx_out`/`tx_in` joins still do a normal (non-partitionwise) join across whichever partitions the query's own filters happen to prune — still benefits from smaller per-partition indexes/less bloat, just not from join-level pruning.
- **Join-column partitioning** (`tx_out`/`tx_in` by `tx_id` instead of their own `id`) → buys actual partitionwise-join pruning on the `tx` join, at the cost of composite-PK churn on the tables that FK into `tx_out.id`/`tx_in.id` directly. Smaller blast radius than the original slot_no proposal (doesn't touch `tx.id`/`block.id` or Rollback.hs at all — only `tx_out`/`tx_in`'s own PK shape), but still a real schema change worth scoping separately before committing to it.

### `tx_metadata` — the cleanest join-column-partitioning candidate found

Unlike `tx_out`/`tx_in`/`datum`, `tx_metadata` has **none** of the blockers:
- `tx_metadata.tx_id → tx.id` FK constraint was already dropped (`migration-2-0025-20221020`), matches Haskell's `-- noreference` (`Base.hs:205`).
- Old `unique_tx_metadata` constraint also dropped (`migration-2-0021`) — no dedup constraint to weaken, unlike `datum`'s hash-uniqueness problem.
- **Nothing references `tx_metadata.id`** at all — no downstream FK, enforced or not.

So `PARTITION BY RANGE (tx_id)` on `tx_metadata` costs nothing structurally — no composite-PK ripple, no constraint weakening — and directly targets the join key already optimized this session (`idx_tx_metadata_tx_id_key`, the CIP-20/message-metadata query). This is the one table on this list where join-column partitioning is close to a free win rather than a tradeoff. Size: 37.6GB total (2026-07-11 reading).

**Correction, measured live post-migration (2026-07-18):** the clean `tx_id`-lookup case (`tx.rs`, `txview.rs`) performed as predicted — pruned to a single partition, 0.6ms, on par with the unpartitioned table. But the `metadata.rs` CIP-20 label-lookup shape (`WHERE tm.key = 674`, joined through a time-scoped `tx`/`block` window) was **not** the safe Nested Loop this doc predicted — it measured **15.5 seconds**, a `Parallel Hash Join` with the small time-windowed `tx`⋈`block` set as build side, but `tx_metadata` as probe side scanned via `Parallel Seq Scan` on every large partition (`Rows Removed by Filter` in the tens of millions each), plus 2.7 seconds of planning alone across 39 partitions. Root cause: `idx_tx_metadata_tx_id_key(tx_id, key)` leads with `tx_id`, not `key` — a query that only knows `key` can't seek into it at all. This gap **predates partitioning** (nothing has led with `key` alone since `idx_tx_metadata_tx_id` was dropped in favor of the composite this session) — partitioning didn't cause it, but made it costlier (Append merge across 39 relations instead of one big scan, plus the per-partition planning tax). Fixed by adding `idx_tx_metadata_key(key)` in `tx_metadata_p.sql`. Lesson generalized: a join-column choice being "correct" for the dominant access pattern doesn't guarantee every secondary filter column already has adequate index support — check each real query site's *actual* leading filter column, not just its join column, same discipline as the `ma_tx_out`/`policy` incident but for a different underlying cause (missing index vs. selectivity-driven plan flip).

**Second correction, same query, after the index fix + `VACUUM ANALYZE`:** adding `idx_tx_metadata_key` and vacuuming (removes a separate first-touch hint-bit/dirty-page tax on freshly bulk-loaded partitions — unrelated to the join question, but adds noise if skipped) still left this query at 17.5s. Root cause turned out to be a **planner join-strategy misjudgment, not a missing index or a partitioning defect**: Postgres's default cost model prefers `Hash Join` (15.5-28s, full `Parallel Seq/Bitmap Scan` of every `tx_metadata` partition matching `key=674` — ~4.1M rows fetched to yield ~2,570 matches) or, with hash join disabled, `Merge Join` (18.5s, 1.3GB external sort spilled to disk) over the actually-fastest option. Forcing `Nested Loop` explicitly (`SET LOCAL enable_hashjoin = off; SET LOCAL enable_mergejoin = off;`) drove the same query to **2.5 seconds** — 6-7x faster than anything the planner picks on its own, confirming the `tx_id` partition-key choice was correct all along; the cost model just consistently misjudges this specific shape (small time-windowed driver set, large partitioned table filtered on a non-partition column). Fix belongs in the application, not the schema: `metadata.rs` should issue those two `SET LOCAL` statements immediately before this specific query, scoped to that transaction only — do **not** set these globally/per-role, since other queries may genuinely benefit from Hash/Merge joins.

## `ma_tx_out` — join-column partitioning by `tx_out_id`, verified against real query usage (2026-07-18)

`ma_tx_out` was already sized in the "Real numbers" table below — 106G total, **1,135,039,232 rows, the largest row count of any table measured in this doc** — but never got an assigned partitioning key. Filled in now:

**Access pattern checked against the actual API consumer** (`../code_blockchain-applied_com__BCA__api_blockchain-applied_com.git/src/api_ada/endpoints/*.rs`, grep across all 11 call sites): every single query joins `ma_tx_out` the same way — `JOIN ma_tx_out maout ON maout.tx_out_id = txout.id` (`asset_utxos.rs:63`, `balance_by_stake.rs:72`, `utxos_by_stake.rs:89`, `utxo_by_outref.rs:64`, `utxos.rs:135`, `txview.rs:332,350`, `tx.rs:119,150`). Zero query sites filter on `ma_tx_out.id` alone.

This makes `ma_tx_out` a better join-column-partitioning candidate than `tx_out`/`tx_in` themselves: `ma_tx_out.tx_out_id` is a *direct* FK target into the same insert batch (the multi-asset row for an output is written in the same block-processing pass as the output itself), not the `tx_in`/`tx_out` cross-chain-age reference the doc flags above as the reason join-column partitioning doesn't pay off there. `tx_out_id` and `ma_tx_out.id` are both strictly-increasing and correlated with each other's insertion order — so `PARTITION BY RANGE (tx_out_id)` gets both the vacuum/maintenance locality win *and* a real chance at partition-aligned access, unlike `tx_id` on `tx_out`/`tx_in`.

**No PK/unique blocker:** `unique_ma_tx_out` was dropped entirely (`migration-2-0021-20221019`) and never re-added — only `PK(id)` remains. Partitioning by `tx_out_id` forces PK to become composite `(id, tx_out_id)`; nothing FKs to `ma_tx_out.id` anywhere in the codebase (grep confirms), so zero ripple.

**Caveat found in the same grep, measured live post-migration (2026-07-18):** 2 of the 11 sites (`asset_utxos.rs:63-66`, `balance_by_stake.rs:70-73`) are "who holds asset X" queries — they filter through `ident`/`multi_asset.policy+name` first, not `tx_out_id`. These get zero partition-pruning benefit from `tx_out_id`-range partitioning (same reasoning the doc already used to reject partitioning `multi_asset` by `policy` below — a content hash has no correlation to recency). The real cost turned out to be **selectivity-dependent, not a fixed bounded overhead** — two measurements against the live 82-partition table, same join shape, different filter:

- **`policy` alone** (367 matching `multi_asset` rows — an artificially broad test, not what any real query site does): planner picked a **Parallel Hash Join**, which by construction fully scans its probe side — `Parallel Seq Scan` on *every one* of the 82 `ma_tx_out` partitions, ignoring `idx_ma_tx_out_ident` entirely. **64 seconds, 8.24M buffer reads (~63GB scanned).** This is because a hash join's probe side must be read in full regardless of any index; an index on the join column only helps a Nested Loop.
- **`policy AND name` together** (1 matching `multi_asset` row — the actual shape both real endpoints use): planner switched to **Nested Loop**, outer = the single `multi_asset` row, inner = `Append` of per-partition `idx_ma_tx_out_ident` scans (mostly `Bitmap Heap Scan`, cheap). **12.7ms total**, matching the doc's original "cheap Append" prediction exactly.

Net: safe for the actual production access pattern (both real call sites filter `policy+name` together, never `policy` alone), but there's a real cliff — if selectivity on the `multi_asset` side ever gets broad enough (many assets under one policy, or a future endpoint that filters by `policy` only), Postgres flips from Nested Loop to Hash Join and the cost becomes a full 82-partition scan. Worth a `SET enable_hashjoin = off` fallback or a covering-index redesign if a broad-policy endpoint is ever added; not needed for what exists today.

**Partition bounds must exactly match `tx_out`'s**, not just cover a similar range, if partitionwise join (`enable_partitionwise_join`) is ever to trigger between the two: Postgres requires identical partition strategy, key type, and boundary values on both sides, not merely overlapping ranges. `ma_tx_out_p.sql` reuses `tx_out_p.sql`'s exact width (6,000,000) and partition count for this reason — free to align even though no current query does a literal two-sided range-restricted join that would trigger partitionwise join today; the practical win right now is per-partition pruning on `tx_out_id` lookups plus vacuum locality, with exact-bound alignment banked for later.

**Third finding, on the write path this time (2026-07-22):** block-retraction rollback got slow. `cardano-db`'s `Rollback.hs` cascades deletes via `WITH deleted AS (DELETE FROM ma_tx_out WHERE id >= $1 RETURNING *) SELECT COUNT(*)::bigint FROM deleted` — the same "own key doesn't match filter column" problem as the `ident` caveat above, just for a `DELETE` instead of a `SELECT`. The PK is `(tx_out_id, id)`, `tx_out_id` leading, so a plain `id >= $1` can't use it at all — the delete must `Append` across all 82 partitions, and without any index on `id` alone, each partition fell back to a full `Seq Scan` of its own heap on a 1.1B-row table. Fixed by adding a plain (non-unique) `idx_ma_tx_out_id(id)`, built via the same lock-free per-partition `CONCURRENTLY` + attach dance (`ma_tx_out_p.sql`). Doesn't eliminate the cross-partition `Append` — can't, `tx_out_id` isn't constrained by this query — but turns each partition's contribution into a cheap index range scan instead of a full heap scan; `id` and `tx_out_id` are highly correlated in practice (both assigned in chain-insert order), so most partitions resolve near-instantly (either "all rows match" or "none do"). Third confirmed instance of the same general lesson this session: choosing a partition key for the dominant *read* pattern doesn't automatically cover every other access path touching the table — rollback/maintenance queries need the same real-usage check as application endpoints do.

## Quantifying expected wins at N = 1, 2, 4, 8, 16, 32, 64 partitions

**Two different effects, don't conflate them:**

### 1. Query speedup — depends entirely on access pattern

- **Queries already served by a good selective index** (e.g. `idx_tx_metadata_tx_id_key`, hash lookups) — a btree descent is already ~O(log rows). Splitting into N partitions makes each per-partition btree shallower by roughly `log(N)` levels — maybe 1-2 fewer page reads at N=64. **Expect near-zero to ~10-20% gain**, and if the query can't be pruned to a single partition (filter doesn't align with partition key), you can actually go *slower* — planner now merges results across multiple `Index Scan` nodes via `Append`/`MergeAppend`, extra planning/execution overhead per partition touched.
- **Queries that currently fall back to Seq Scan / large range scans without a good index** — this is where partitioning wins big, close to linear: cost ∝ (partitions actually touched)/(N). We saw this directly a few turns ago: `block` seq-scanned 2.7M rows cold from disk, 1537ms. If that table were split N=64 ways by time/id and the query only needed the newest partition, it'd scan ~1/64th of the data — same shape of win as what `ANALYZE` alone already delivered here by fixing the *plan choice*; partitioning would deliver a similar order-of-magnitude win *structurally*, without depending on stats staying fresh.
- **Cache-locality effect (the point you raised) is likely the biggest real-world win for this workload.** `tx_out`/`tx_in`/`ma_tx_out` full tables + indexes are plausibly tens of GB — if that exceeds `shared_buffers`/OS cache, every index descent risks a physical page read (exactly what happened in the `block` regression: 364199 blocks read ≈ 2.8GB from disk, 30x slower than the fully-cached case). Partitioning concentrates the *actively queried* (recent) data's indexes into a much smaller footprint — at N=64, if each partition is ~1/64th the size, a working set that didn't fit in RAM unpartitioned may fit entirely once scoped to 1-2 hot partitions, converting random disk IO into memory hits consistently. This isn't a Big-O argument, it's "does the hot slice fit in RAM" — binary and large when it flips (5-50x swings observed in practice), and it's the effect the two `tx_metadata` query runs earlier in this conversation demonstrated directly (98k cache hits + 0 disk reads = 72ms; same query cold = 1537ms).

### 2. Autovacuum/autoanalyze locality — the more reliable, more linear win

This workload is append-mostly (chain tip inserts) with occasional delete bursts near the tip (rollbacks). Old partitions become static once several blocks deep and, once frozen, autovacuum/autoanalyze essentially stop touching them — a partition's maintenance cost is driven by *that partition's own* `n_dead_tup`/`n_mod_since_analyze` relative to *that partition's own* row count, not the whole table's.

- If essentially all churn concentrates in the newest partition (true for this chain-tip-insert workload), routine vacuum/analyze cost scales ≈ `T/N` — **this scaling is close to linear and holds up better than the query-speedup case**, because it doesn't depend on query shape, just on data being append-ordered (which it is).
- This directly explains the earlier `block` staleness incident: 70k mod count never crossed the 10%-of-2.7M-rows autoanalyze threshold. At N=64, a same-sized recent partition would be ~42k rows — 70k mod count would trip the threshold *repeatedly*, keeping stats fresh automatically instead of requiring a manual `ANALYZE`.
- Diminishing/negative returns kick in from partition-count overhead itself (catalog size, autovacuum launcher scheduling across many relations, planner constraint-exclusion cost) — typically manageable well past N=64 for a single table, this is not the limiting factor at the scale you're asking about.

## Real numbers (2026-07-11): shared_buffers=8GB

| table | total | table | indexes | rows |
|---|---|---|---|---|
| tx_out | 116G | 66G | 50G | 351,504,096 |
| ma_tx_out | 106G | 65G | 41G | 1,135,039,232 |
| tx_in | 40G | 20G | 20G | 340,114,272 |
| redeemer | 9.6G | 7.0G | 2.6G | 59,240,440 |
| ma_tx_mint | 1.7G | 1.1G | 0.66G | 17,937,846 |
| datum | 41.6G | 37.8G | 3.83G | (not queried) |

Combined total_size (table+index) across these 6: **~315GB vs 8GB shared_buffers → ~39x oversubscribed today** (updated from 273GB/34x after adding `datum`).

**Index-size-only ÷ N (optimistic, index-only-scan case), incl. datum:**

| N | sum of (each table's index_size / N) | vs 8GB |
|---|---|---|
| 1 | 118.1G | 14.8x over |
| 2 | 59.1G | 7.4x over |
| 4 | 29.5G | 3.7x over |
| 8 | 14.8G | 1.8x over |
| 16 | 7.4G | ~fits (edge) |
| 32 | 3.7G | fits, headroom |
| 64 | 1.8G | fits comfortably |

Break-even point barely moves with datum added (`datum` is small relative to `tx_out`/`ma_tx_out`) — still N≈16 edge, N=32-64 for real headroom. Using conservative full total_size÷N (general workload, incl. heap fetches, ~315GB base): break-even shifts further out, to **N≈64**.

`datum` was already in the own-`id`-partitioning candidate list above (`block`/`tx`/`tx_out`/`tx_in`/`datum`) based on the FK/dedup analysis — these real numbers confirm it belongs there on size grounds too, same tier as `redeemer`.

**Conclusion: N=16 is roughly the break-even point where a single hot (recent) partition's indexes start fitting in the current 8GB cache; N=32-64 leaves real headroom** for `tx`/`block`/`stake_address`/other tables competing for the same buffer pool, plus OS page cache as a second tier. Below N=16, still mostly disk-bound on hot-data access, same as unpartitioned today. This is the dominant, most confidently quantifiable win — bigger than the index-descent-depth argument (which only saves ~10-20%) and more directly tied to the `block` regression observed earlier in this conversation (2.8GB cold disk read → 30x slowdown from the *identical* mechanism: working set exceeding cache).

Caveat: table sizes only grow from here — this break-even shifts over time with fixed-N partitioning. Reinforces the earlier pg_partman recommendation: define partitions by **fixed width** (e.g. fixed id-range per partition), not fixed count, so the hot partition's absolute size — and therefore its cache-fit — stays roughly constant as the chain grows, rather than degrading back toward today's oversubscribed state.

## Tables considered and rejected for partitioning (2026-07-11)

Checked six more tables against the same criteria. None make the cut — useful to state the general rule explicitly rather than re-litigate per table in the future.

**General rule:** partition a table only when **both** hold — (1) size actually threatens the cache budget or makes vacuum slow (rough floor around ~10GB, judging by where `redeemer`/`ma_tx_mint` sit vs. the tables below), **and** (2) the partition key correlates with access frequency, so "hot" data concentrates into a few partitions instead of staying spread evenly across all of them forever.

**Small `tx_id`-bearing tables — fail test (1), size:** `collateral_tx_out` (5G), `extra_key_witness` (4.16G), `reference_tx_in` (3.25G), `collateral_tx_in` (2.8G). Structurally fine candidates — append-only, chain-tip-correlated, same shape as `tx_out`/`tx_in` — but all comfortably fit within the 8GB `shared_buffers` budget on their own already. The entire case for partitioning the big tables was "working set exceeds cache" (315GB vs 8GB) and "vacuum on 100GB+ tables stalls." Neither applies at 2-5GB. Partitioning adds catalog/pg_partman overhead for a win that doesn't exist here. Skip.

**`multi_asset` (2.35G), partition by `policy`?** Checked constraints: `ma_tx_mint_ident_fkey`/`ma_tx_out_ident_fkey` (referencing `multi_asset.id`) were both dropped (`migration-2-0022-20221020`), so no composite-PK ripple risk structurally. But `policy` is a content hash with no correlation to insertion time or query frequency — `HASH`/`LIST` partitioning by policy spreads rows evenly without concentrating hot tokens anywhere, and `RANGE` doesn't apply to a hash value at all. Also tiny, already fits in cache whole. No mechanism for a win. Skip.

**`stake_address` (1.92G) — rejected for a different reason than size.** This one breaks the *core assumption* behind every partitioning argument in this doc: recent = hot. A stake address created in 2017 gets touched just as often as one created yesterday — active addresses scatter across the entire id range, not concentrated at the chain tip. Partitioning by `id` wouldn't shrink the actual working set at all — every partition stays equally hot indefinitely. Also has a large FK fan-in (`tx_out`, `delegation`, `reward`, `stake_registration`/`deregistration`, pool ownership) — more ripple risk than most tables discussed, for zero locality benefit. Skip — access-pattern failure, not a size failure.

## Suggested next step

This is presented as an evaluation, not a commitment. If you want to proceed, recommend starting with a prototype of the **id-range partitioning** approach (lower risk) on `tx_out` alone (largest/hottest table per the earlier pg_stat_statements analysis) to validate maintenance-window and query-planner behavior before deciding whether to extend it further. Once that's validated, separately evaluate whether the `tx_id`-partitioning-for-join-pruning path (previous section) is worth its smaller, but still real, composite-PK blast radius. Full deterministic-slot-key rewrite would need its own dedicated plan (schema migration + Haskell `Id` type changes + EBB backfill + Rollback.hs audit) given the blast radius above.
