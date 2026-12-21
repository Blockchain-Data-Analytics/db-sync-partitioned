-- partition table public.tx_metadata
--
-- Per plan_tx_partitioning.md ("tx_metadata -- the cleanest
-- join-column-partitioning candidate found"): partition key = tx_id, not
-- tx_metadata's own id. Unlike tx_out/tx_in, this one has NONE of the
-- blockers:
--   - tx_metadata_tx_id_fkey was already dropped (migration-2-0025-20221020)
--   - unique_tx_metadata(key, tx_id) was already dropped entirely
--     (migration-2-0021-20221019) and never re-added -- unlike tx_out's
--     unique_txout or datum's unique_datum, there is NO unique constraint
--     to weaken here at all.
--   - Nothing FKs to tx_metadata.id anywhere in the codebase.
-- Size: 37.6GB total (2026-07-11 reading, plan_tx_partitioning.md).
--
-- Verified against every query site in
-- ../code_blockchain-applied_com__BCA__api_blockchain-applied_com.git:
--   - tx.rs:174, txview.rs:364 join directly `tm.tx_id = tx.id` -- the
--     clean case, exactly the tx_out_id/ma_tx_out shape.
--   - metadata.rs:127-130 (CIP-20 label lookup) filters `tm.key = $1`
--     first, joined through tx/block on a time window -- NOT a tx_id
--     filter directly. But the driving relation is the time-scoped
--     tx/block set (default: last 1 day), which is small -- expect a
--     Nested Loop probing tx_metadata by tx_id per matching tx, which IS
--     partition-friendly (unlike ma_tx_out's policy-only case, which was
--     a Hash Join forced to scan every partition). Test this explicitly
--     below rather than assume -- a caller passing a very wide
--     after/before range could still flip the plan.
--
-- PK inline from the start, leading with tx_id (not id): this is a FRESH
-- table build, not an in-place PK-order fix on an already-populated live
-- table -- no CONCURRENTLY/ATTACH dance needed like ma_tx_out_p.sql's
-- correction. tx_id leads because every real query site filters/joins by
-- tx_id, not id -- the PK's own btree then directly serves plain
-- "WHERE tx_id = ..." lookups. idx_tx_metadata_tx_id_key(tx_id, key)
-- (added this session, migration-4-0010) stays -- it is NOT made
-- redundant by the PK: it covers the tx_id+key combo (the metadata.rs
-- per-tx probe shape), which the 2-column PK (tx_id, id) doesn't serve
-- since id isn't key.
--
-- Bounds chosen to match tx_p.sql exactly (width 6,000,000, end_i=38):
-- tx_metadata.tx_id lives in the same domain as tx.id (direct FK target,
-- not an indirect cross-reference), so aligning bounds banks the same
-- partitionwise-join potential noted for ma_tx_out/tx_out -- free to do,
-- even though no current query does a literal two-sided range-restricted
-- join that would trigger it today.

---

-- run first, fill in below:
SELECT MIN(tx_id), MAX(tx_id) FROM public.tx_metadata; -- MIN: 2547379, MAX: 123119932

---

CREATE TABLE tx_metadata_p (
    id bigint NOT NULL DEFAULT nextval('tx_metadata_id_seq'::regclass),
    key word64type NOT NULL,
    json jsonb NULL,
    bytes bytea NOT NULL,
    tx_id bigint NOT NULL,
    CONSTRAINT tx_metadata_p_pkey PRIMARY KEY (tx_id, id)
) PARTITION BY RANGE (tx_id);

---

-- fixed-width partitions -- MUST match tx_p.sql's width/end_i exactly if
-- you want the partitionwise-join alignment noted above (see header).

DO $$
DECLARE
    i integer;
    width bigint := 6000000;
    end_i integer := 38; -- keep identical to tx_p.sql's end_i
BEGIN
    FOR i IN 0..end_i LOOP
        EXECUTE format(
            'CREATE TABLE tx_metadata_part_%s
             PARTITION OF tx_metadata_p
             FOR VALUES FROM (%s) TO (%s)',
            i, i::bigint * width, (i+1)::bigint * width
        );
        -- tx_metadata has no autovacuum overrides in migration-4-0010
        -- (only block/tx/tx_out/tx_in/ma_tx_out/ma_tx_mint/redeemer do) --
        -- added here anyway for consistency with the other _p.sql files.
        EXECUTE format(
            'ALTER TABLE tx_metadata_part_%s SET (
                autovacuum_analyze_scale_factor = 0.01,
                autovacuum_analyze_threshold = 2000,
                autovacuum_vacuum_cost_limit = 2000
            )', i
        );
    END LOOP;
END $$;

CREATE TABLE tx_metadata_part_default
PARTITION OF tx_metadata_p DEFAULT;
-- monitor this one: rows here (tx_id beyond end_i*width, i.e. new chain
-- tip inserts once this table is live) get none of the partition-pruning
-- benefit. Premake more partitions ahead of chain tip before swapping in,
-- same caveat as pg_partman's p_premake in the doc.

ALTER TABLE tx_metadata_part_default SET (
    autovacuum_analyze_scale_factor = 0.01,
    autovacuum_analyze_threshold = 2000,
    autovacuum_vacuum_cost_limit = 2000
);

DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT inhrelid::regclass AS child
    FROM pg_inherits
    WHERE inhparent = 'tx_metadata_p'::regclass
  LOOP
    EXECUTE format('ALTER TABLE %s OWNER TO cardano', r.child);
  END LOOP;
END $$;

---

-- Data copy, batched per partition width -- NOT a single INSERT...SELECT.
-- Same reasoning as the other _p.sql files: no resume point if a giant
-- single INSERT fails partway. Batched by tx_id (the partition key), not
-- by tx_metadata's own id.

DO $$
DECLARE
    i integer;
    width bigint := 6000000;
    end_i integer := 38; -- same as above
BEGIN
    FOR i IN 0..end_i LOOP
        RAISE NOTICE 'copying tx_id range % to %', i::bigint*width, (i+1)::bigint*width - 1;
        INSERT INTO tx_metadata_p (id, key, json, bytes, tx_id)
        SELECT id, key, json, bytes, tx_id
        FROM tx_metadata
        WHERE tx_id >= i::bigint*width AND tx_id < (i+1)::bigint*width;
        COMMIT;
    END LOOP;
END $$;

-- catch anything at/after the premade range (chain tip moved on during copy)
-- -- keep the upper bound (39 below) in sync with end_i+1 above before running.
INSERT INTO tx_metadata_p (id, key, json, bytes, tx_id)
SELECT id, key, json, bytes, tx_id
FROM tx_metadata
WHERE tx_id >= 39::bigint*6000000; -- keep in sync with end_i above

---

SELECT COUNT(*) FROM tx_metadata;   -- 137352236
SELECT COUNT(*) FROM tx_metadata_p; -- 137352236

---

-- swap in. This needs an ACCESS EXCLUSIVE lock and db-sync must be paused
-- (or briefly blocked) around this -- tx_metadata is hot-write (every tx
-- carrying metadata inserts here). Re-run the "catch anything" INSERT
-- above immediately before this block to minimize the gap.

ALTER TABLE IF EXISTS public.tx_metadata_p
    OWNER to cardano;

BEGIN;

LOCK TABLE tx_metadata IN ACCESS EXCLUSIVE MODE;

ALTER TABLE tx_metadata RENAME TO tx_metadata_old;
ALTER TABLE tx_metadata_p RENAME TO tx_metadata;
ALTER SEQUENCE tx_metadata_id_seq OWNED BY tx_metadata.id;

COMMIT;

--

REVOKE ALL ON TABLE public.tx_metadata FROM readonly_users;
GRANT ALL ON TABLE public.tx_metadata TO cardano;
GRANT SELECT ON TABLE public.tx_metadata TO readonly_users;

---
-- check which views are referenced:
SELECT DISTINCT dependent_ns.nspname AS schema, dependent_view.relname AS view_name
FROM pg_depend
JOIN pg_rewrite ON pg_depend.objid = pg_rewrite.oid
JOIN pg_class AS dependent_view ON pg_rewrite.ev_class = dependent_view.oid
JOIN pg_class AS source_table ON pg_depend.refobjid = source_table.oid
JOIN pg_namespace dependent_ns ON dependent_ns.oid = dependent_view.relnamespace
WHERE source_table.relname = 'tx_metadata_old'
  AND dependent_view.relkind = 'v';
---

-- recreate on the (renamed) partitioned parent -- CREATE INDEX on a
-- partitioned table auto-propagates to every existing + future partition.
-- NOT redundant with the PK: key isn't part of PK (tx_id, id).

CREATE INDEX IF NOT EXISTS idx_tx_metadata_tx_id_key
    ON public.tx_metadata USING btree (tx_id, key) TABLESPACE fastidx;

-- ADDED after live testing below: idx_tx_metadata_tx_id_key leads with
-- tx_id, not key -- a query that only knows key (metadata.rs's CIP-20
-- label lookup) can't seek into it at all. Measured live: 15.5s, Parallel
-- Seq Scan (not Index Scan) on every large partition, Rows Removed by
-- Filter in the tens of millions per partition. This isn't caused by
-- partitioning -- nothing led with key alone since idx_tx_metadata_tx_id
-- was dropped in favor of the (tx_id, key) composite this session -- but
-- partitioning does make the gap costlier (Append merge across 39
-- partitions, 2.7s of planning alone). Fixes the gap regardless of
-- partitioning scheme:
CREATE INDEX IF NOT EXISTS idx_tx_metadata_key
    ON public.tx_metadata USING btree (key) TABLESPACE fastidx;

---

-- REQUIRED before judging query performance: the batched INSERT...SELECT
-- copy-in never sets transaction-visibility hint bits -- that happens on
-- first read of each page, which dirties it and forces a write-back.
-- Measured live: without this, a Bitmap Heap Scan on a freshly-loaded
-- partition spent 16.5s re-fetching/dirtying heap pages while its own
-- Bitmap Index Scan underneath took 220ms -- entirely a cold-page tax,
-- not the index or partitioning scheme. Run this once, before any
-- EXPLAIN ANALYZE below, or the numbers will look far worse than they are:
VACUUM ANALYZE tx_metadata;

---

-- RESOLVED (2026-07-18): after the key index + vacuum, the metadata.rs
-- query still took 17.5s. Root cause: planner join-strategy misjudgment,
-- not the index or partitioning. Postgres defaults to Hash Join (~15-28s,
-- full scan of every partition matching key=674 -- ~4.1M rows fetched to
-- yield ~2,570 matches) or, with hash join disabled, Merge Join (18.5s,
-- 1.3GB external sort spilled to disk). Forcing Nested Loop instead:
--   SET LOCAL enable_hashjoin = off;
--   SET LOCAL enable_mergejoin = off;
-- drove the SAME query to 2.5s -- 6-7x faster than anything the planner
-- picks on its own. Confirms tx_id was the right partition key all along;
-- the cost model just misjudges this shape (small time-windowed driver
-- set vs. a large partitioned table filtered on a non-partition column).
-- FIX BELONGS IN THE APP, NOT HERE: metadata.rs should issue those two
-- SET LOCAL statements immediately before this specific query, scoped to
-- that transaction only -- do NOT set these globally/per-role, other
-- queries may genuinely benefit from Hash/Merge joins.

---
-- adding an index on (key, tx_id) complements the other compound index for other queries
-- that match on a key and a range of tx_id
-- 1. index stub on parent
CREATE INDEX idx_tx_metadata_key_tx_id ON ONLY public.tx_metadata
    (key, tx_id) TABLESPACE fastidx;

-- 2. build index on every partition; run in `psql`
SELECT format(
    'CREATE INDEX CONCURRENTLY %I ON %I (key, tx_id) TABLESPACE fastidx;',
    c.relname || '_key_tx_id_idx', c.relname
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'tx_metadata'::regclass
ORDER BY c.relname;
\gexec

-- 3. attach partition indexes to the parent's stub
SELECT format(
    'ALTER INDEX idx_tx_metadata_key_tx_id ATTACH PARTITION %I;',
    c.relname || '_key_tx_id_idx'
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'tx_metadata'::regclass
ORDER BY c.relname;
\gexec

---

-- test query planner for partition pruning:

-- the clean case (tx.rs, txview.rs): join/filter by tx_id directly --
-- should prune to a single partition.
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.tx_metadata WHERE tx_id = 100000000;
-- "QUERY PLAN"
-- "Index Scan using tx_metadata_part_16_tx_id_key_idx on tx_metadata_part_16 tx_metadata  (cost=0.43..57.94 rows=29 width=156) (actual time=0.582..0.585 rows=1 loops=1)"
-- "  Index Cond: (tx_id = 100000000)"
-- "  Buffers: shared hit=3 read=1"
-- "Planning Time: 0.180 ms"
-- "Execution Time: 0.607 ms"

EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.tx_metadata_old WHERE tx_id = 100000000;
-- "QUERY PLAN"
-- "Index Scan using ""idx_tx_metadata_tx_id_key-old"" on tx_metadata_old  (cost=0.57..1746.63 rows=966 width=169) (actual time=0.428..0.429 rows=1 loops=1)"
-- "  Index Cond: (tx_id = 100000000)"
-- "  Buffers: shared read=5"
-- "Planning:"
-- "  Buffers: shared hit=30 read=3"
-- "Planning Time: 0.645 ms"
-- "Execution Time: 0.441 ms"

-- the metadata.rs shape: filter by key, joined through a time-scoped tx
-- set. Expect a Nested Loop driven from tx (small after the time filter)
-- probing tx_metadata by tx_id -- NOT the ma_tx_out/policy-only Hash Join
-- trap. Confirm with a real popular label (e.g. 674) and a narrow window
-- first; widen the window to see if/when the plan flips.
EXPLAIN (ANALYZE, BUFFERS)
SELECT tm.* FROM public.tx_metadata tm
JOIN public.tx tx ON tx.id = tm.tx_id
JOIN public.block b ON b.id = tx.block_id
WHERE tm.key = 674
  AND b.time >= now() - INTERVAL '3 days'
  AND b.time < now();


----
-- 1. invalid parent-only stub -- instant, no data scan
CREATE INDEX idx_tx_metadata_id ON ONLY public.tx_metadata
    USING btree (id) TABLESPACE fastidx;

-- 2. build the real index on every partition, one CONCURRENTLY build at a
-- time -- generate then \gexec (psql only, not a DO block: CONCURRENTLY
-- can't run inside a transaction):
SELECT format(
    'CREATE INDEX CONCURRENTLY %I ON %I USING btree (id) TABLESPACE fastidx;',
    c.relname || '_id_idx', c.relname
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'tx_metadata'::regclass
ORDER BY c.relname;
\gexec

-- 3. attach each to the parent stub (fast, catalog-only):
SELECT format(
    'ALTER INDEX idx_tx_metadata_id ATTACH PARTITION %I;',
    c.relname || '_id_idx'
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'tx_metadata'::regclass
ORDER BY c.relname;
\gexec

-- 4. confirm valid + all 82 attached
SELECT indexrelid::regclass, indisvalid
FROM pg_index WHERE indexrelid = 'idx_tx_metadata_id'::regclass;

SELECT count(*) FROM pg_inherits WHERE inhparent = 'idx_tx_metadata_id'::regclass;
-- must read 40
