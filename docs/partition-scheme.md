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
   found no `ON CONFLICT` use against them, but this must be confirmed (and documented as a known trade-off).
   Stock constraints `unique_txin`, `unique_tx_metadata`, `unique_ma_tx_out` were already dropped by db-sync migration 2-0021.
2. **Default partitions exist on every table.** Inserts above the premade range land there silently (no failure, but no
   pruning, and moving rows out later needs a lock). `partitionctl maintain` must create partitions ahead of the tip and
   `verify` must alert on rows in a default partition. Premade headroom is a finite safety margin, not a plan.
3. **Range-table triggers vs. rollbacks.** All three range triggers fire only on INSERT and keep the *lowest* anchor
   (`ON CONFLICT DO NOTHING` / `DO UPDATE ... LEAST`). After a db-sync rollback that crosses a window boundary
   (10,000 blocks for `block_tx_ranges`, 250,000 tx ids for `tx_tx_in/out_ranges`), a later window's anchor can keep a
   `min_tx_id` from rolled-back transactions, while re-inserted transactions get new, higher ids (sequences are not reset).
   A range computed as `[anchor_n, anchor_n+1)` could then miss re-inserted rows of window n. This follows from reading the
   functions and is not yet reproduced: test on a copy, and if confirmed add a DELETE trigger or a repair step in `verify`.
4. **Trigger cost on the sync path differs per trigger.** `ensure_tx_tx_in_range` / `ensure_tx_tx_out_range` return immediately
   unless the row is among the first 10 of a 250,000 window. `ensure_block_tx_range_anchor` has no such guard: for every
   inserted `tx` row it looks up the block and attempts an insert (the design comment says "every 10000 blocks", the
   code does not). Measure (phase 4).
5. **Functions** are in `sql/reference/functions/` (owners and grants stripped). The deployed
   `ensure_block_tx_range_anchor` matches `sql/reference/block_tx_ranges.sql` apart from formatting.
