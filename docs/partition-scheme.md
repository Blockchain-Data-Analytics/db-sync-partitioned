# Partition scheme (mainnet, as deployed 2026-12-09)

Source of truth: schema-only dump of the production database (PostgreSQL 18.7).
Full generated inventory with all parent indexes and triggers:
[partition-scheme.generated.md](partition-scheme.generated.md) (`tools/schema_inventory.py`).

## Tables

| Table | Key | Width | Partitions premade | Default partition | Primary key on parent |
|---|---|---|---:|---|---|
| `tx` | `id` | 6,000,000 ids | 39 (to 234M) | yes | `(id)`, `unique (hash, id)` |
| `tx_in` | `id` | 6,000,000 ids | 81 (to 486M) | yes | `(id)` |
| `tx_out` | `id` | 6,000,000 ids | 81 (to 486M) | yes | `(id)`, `unique (tx_id, index, id)` |
| `ma_tx_out` | `tx_out_id` | 6,000,000 ids | 81 (to 486M) | yes | unique index `(tx_out_id, id)` |
| `tx_metadata` | `tx_id` | 6,000,000 tx ids | 39 (to 234M) | yes | `(tx_id, id)` |
| `redeemer` | `id` | 3,000,000 ids | 30 (to 90M) | yes | `(id)` |
| `reward` | `spendable_epoch` | 10 epochs | 81 (to epoch 810) | yes | none; `unique (spendable_epoch, addr_id, type, pool_id)` |
| `epoch_stake` | `epoch_no` | 10 epochs (first partition 210) | 61 (to epoch 810) | yes | `(id, epoch_no)`, `unique (epoch_no, addr_id, pool_id)` |

Deliberately not partitioned: `block` (too small to benefit). `datum` is a future candidate (key undecided: own `id` as in the old draft, or `tx_id` with a composite key like `tx_metadata`); the draft is in `sql/experimental/`.
All partitions are named `<table>_part_<n>` / `<table>_part_default`; ranges are contiguous.
The toolkit creates partitions named `<table>_p<lower bound>` / `<table>_default` (pg_partman convention, plan.md phase 2); production predates that and still uses the names above.

## Helper objects (schema `analytics`)

Only objects the partitioned tables depend on are part of this repository:

- Range tables `block_tx_ranges`, `tx_tx_in_ranges`, `tx_tx_out_ranges`, maintained by `AFTER INSERT ... FOR EACH ROW`
  triggers on `tx`, `tx_in` and `tx_out` (functions `ensure_block_tx_range_anchor`, `ensure_tx_tx_in_range`,
  `ensure_tx_tx_out_range`).
- `analytics.addr_hash(text)`, required by the `tx_out` expression index `ix_tx_out_addrhash_id`.
- Extra `tx_out` indexes beyond stock: hash index on `address`, btree on `analytics.addr_hash(address), id`,
  partial index on `consumed_by_tx_id IS NULL`.

BCA's other analytics objects (export tables, event/block-time triggers on `block`, helper functions, views)
are unrelated to partitioning and are deliberately not published here.

## Behavioural differences versus stock db-sync (review before publishing)

1. **Uniqueness is no longer enforced for `tx.hash` and `(tx_out.tx_id, tx_out.index)`.** A partitioned unique constraint
   must include the partition key, so stock `unique_tx(hash)` became `(hash, id)` and `unique_txout(tx_id, index)` became
   `(tx_id, index, id)`. Because `id` is unique, these no longer prevent duplicates. A grep of this db-sync checkout
   found no `ON CONFLICT` use against them (confirmed, see below), so this is a documented trade-off.
   Stock constraints `unique_txin`, `unique_tx_metadata`, `unique_ma_tx_out` were already dropped by db-sync migration 2-0021.
   **Check against db-sync (checkout 13.7.2.1 + 16 local commits, 2026-12-14):**
   - `tx`, `tx_out`, `tx_in`, `ma_tx_out`, `tx_metadata`, `redeemer`: plain `INSERT`/`insertBulk` with `NoConflict`; no
     `ON CONFLICT`, no reference to `unique_tx` / `unique_txout` (or their `_p` names) anywhere in `cardano-db`
     or `cardano-db-sync`. Lookups by hash (`queryTxId`: `WHERE hash = $1`, `rowMaybe`) still use the `(hash, id)` index,
     but would silently take one row if a duplicate existed.
   - `reward` / `epoch_stake`: db-sync uses `ON CONFLICT ON CONSTRAINT unique_reward` / `ON CONFLICT (epoch_no, addr_id, pool_id)`.
     Both constraint names and columns exist on the partitioned parents. Scratch PostgreSQL 16 test: both clauses work on a
     partitioned table and ignore the duplicate (not run on 18, not run against real db-sync).
     `unique_reward` is `(spendable_epoch, addr_id, type, pool_id)` while db-sync's `addAnyConstraint` would create
     `(addr_id, type, earned_epoch, pool_id)`. `earned_epoch` is generated from `spendable_epoch` and `type`
     (refund: same epoch, else minus 2), so the two are equivalent except for epochs 0-2, where no rewards occur.
     db-sync skips adding the constraint when `unique_reward` already exists (`queryHasConstraint`, by name).
   - Not partitioned, so unaffected: `datum`, `redeemer_data`, `script`, `multi_asset` use `insertCheckUnique`
     (`ON CONFLICT (hash)`). **Partitioning `datum` by `id` or `tx_id` would break this**: db-sync needs a unique index on
     `hash` alone (phase 8 blocker, not only a trade-off).
   - Practical effect: the removed constraints were a safety net only. A duplicate `tx.hash` or `(tx_id, index)` would now be
     stored instead of raising. It can only arise from a db-sync bug or a replay without rollback; `verify` should check
     for it (`GROUP BY hash HAVING count(*) > 1`).
   - Tests: db-sync's own suites (`cardano-db/test`, `cardano-chain-gen/test`) run against the stock schema and do not
     cover the partitioned one. Not run here. A partitioned-schema run is a phase 6 item.
2. **Default partitions exist on every table.** Inserts above the premade range land there silently (no failure, but no
   pruning, and moving rows out later needs a lock). `partitionctl maintain` must create partitions ahead of the tip and
   `verify` must alert on rows in a default partition. Premade headroom is a finite safety margin, not a plan.
3. **Range-table triggers vs. rollbacks.** All three range triggers fire only on INSERT and keep the *lowest* anchor
   (`ON CONFLICT DO NOTHING` / `DO UPDATE ... LEAST`). After a db-sync rollback that crosses a window boundary
   (10,000 blocks for `block_tx_ranges`, 250,000 tx ids for `tx_tx_in/out_ranges`), a later window's anchor can keep a
   `min_tx_id` from rolled-back transactions, while re-inserted transactions get new, higher ids (sequences are not reset).
   A range computed as `[anchor_n, anchor_n+1)` could then miss re-inserted rows of window n. This follows from reading the
   functions and is not yet reproduced: test on a copy, and if confirmed add a DELETE trigger or a repair step in `verify`.
   **Confirmed separate failure (2026-12-17, mainnet):** after a rollback removed block 14440000, the next `tx` insert
   crashed db-sync: `ensure_block_tx_range_anchor` read `block.time` for the exact id `(block_id/10000)*10000`, got NULL,
   and `first_block_time NOT NULL` fires before `ON CONFLICT DO NOTHING`. Fixed: the trigger now takes the time of the
   first existing block in the window (same rule as the initial population). db-sync runs the rollback and the next insert
   in one transaction, so the failed run left the old state in place; the restart with the new function passed. The
   anchor row keeps the rolled-back `min_tx_id` (observed: 128961141 vs real 128961147), harmless as a lower bound.
4. **Trigger cost on the sync path differs per trigger.** `ensure_tx_tx_in_range` / `ensure_tx_tx_out_range` return immediately
   unless the row is among the first 10 of a 250,000 window. `ensure_block_tx_range_anchor` has no such guard: for every
   inserted `tx` row it looks up the block and attempts an insert (the design comment says "every 10000 blocks", the
   code does not). Measure (phase 4).
5. **Functions** are in `sql/reference/functions/` (owners and grants stripped). The deployed
   `ensure_block_tx_range_anchor` matches `sql/reference/block_tx_ranges.sql` apart from formatting.
