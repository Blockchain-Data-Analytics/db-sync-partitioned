-- partition table public.ma_tx_out
--
-- Per plan_tx_partitioning.md ("ma_tx_out -- join-column partitioning by
-- tx_out_id, verified against real query usage"): partition key =
-- tx_out_id, NOT ma_tx_out's own id. Verified against every query site in
-- ../code_blockchain-applied_com__BCA__api_blockchain-applied_com.git --
-- all 11 hits join `ma_tx_out` via `maout.tx_out_id = txout.id`. Unlike
-- tx_in/tx_out's tx_id cross-reference (which can span years), tx_out_id
-- here points at a row written in the SAME insert batch -- correlated with
-- ma_tx_out.id, not a cold historical lookup.
--
-- Partition bounds below are DELIBERATELY IDENTICAL to tx_out_p.sql's
-- (width 6,000,000, same partition count) -- partitionwise join
-- (enable_partitionwise_join) only ever fires when both sides of a join
-- have matching partition strategy + boundary values, not just an
-- overlapping range. Keep these two files' width/end_i in sync by hand.
--
-- Caveat (from the doc): 2 of 11 query sites (asset_utxos.rs,
-- balance_by_stake.rs) filter through `ident` first, not `tx_out_id` --
-- those get zero pruning here (same as multi_asset.policy, no correlation
-- with recency), but idx_ma_tx_out_ident still exists per-partition so the
-- cost stays an Append of cheap per-partition index scans, not a seq scan.
--
-- Current ma_tx_out (2026-07-11 reading, plan_tx_partitioning.md): 106G
-- total, 65G table, 41G indexes, 1,135,039,232 rows -- largest row count
-- of any table measured in the doc.

---

-- run first, fill in below (this is tx_out_id, i.e. tx_out.id's range --
-- should closely track tx_out_p.sql's own MIN/MAX(id) reading):
SELECT MIN(tx_out_id), MAX(tx_out_id) FROM public.ma_tx_out; -- min: 11147810, max: 353633055

---

CREATE TABLE ma_tx_out_p (
    id bigint NOT NULL DEFAULT nextval('ma_tx_out_id_seq'::regclass),
    ident bigint NOT NULL,
    quantity word64type NOT NULL,
    tx_out_id bigint NOT NULL,
    -- unique_ma_tx_out was dropped entirely in migration-2-0021-20221019
    -- and never re-added -- only PK(id) exists today. tx_out_id appended:
    -- partitioned tables require every unique constraint (PK included)
    -- to include the partition key column. tx_out_id leads (not id):
    -- no other unique constraint competes for column order here, and
    -- every real query site filters by tx_out_id -- leading with it
    -- makes the PK's own btree double as that lookup index, so the
    -- separate idx_ma_tx_out_tx_out_id below is skipped as redundant.
    CONSTRAINT ma_tx_out_p_pkey PRIMARY KEY (tx_out_id, id)
) PARTITION BY RANGE (tx_out_id);

---

-- fixed-width partitions -- MUST match tx_out_p.sql's width/end_i exactly
-- (see header). Adjust only if you also re-adjust tx_out_p.sql to match.

DO $$
DECLARE
    i integer;
    width bigint := 6000000;
    end_i integer := 80; -- keep identical to tx_out_p.sql's end_i
BEGIN
    FOR i IN 0..end_i LOOP
        EXECUTE format(
            'CREATE TABLE ma_tx_out_part_%s
             PARTITION OF ma_tx_out_p
             FOR VALUES FROM (%s) TO (%s)',
            i, i::bigint * width, (i+1)::bigint * width
        );
        -- carry over the same autovacuum tuning ma_tx_out already has
        -- (migration-4-0010) -- storage params on a partitioned parent
        -- do NOT propagate to partitions automatically, must set per-child.
        EXECUTE format(
            'ALTER TABLE ma_tx_out_part_%s SET (
                autovacuum_analyze_scale_factor = 0.01,
                autovacuum_analyze_threshold = 2000,
                autovacuum_vacuum_cost_limit = 2000
            )', i
        );
    END LOOP;
END $$;

CREATE TABLE ma_tx_out_part_default
PARTITION OF ma_tx_out_p DEFAULT;
-- monitor this one: rows here (tx_out_id beyond end_i*width, i.e. new
-- chain tip inserts once this table is live) get none of the
-- partition-pruning benefit. Premake more partitions ahead of chain tip
-- before swapping in, same caveat as pg_partman's p_premake in the doc.

ALTER TABLE ma_tx_out_part_default SET (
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
    WHERE inhparent = 'ma_tx_out_p'::regclass
  LOOP
    EXECUTE format('ALTER TABLE %s OWNER TO cardano', r.child);
  END LOOP;
END $$;

---

-- Data copy, batched per partition width -- NOT a single INSERT...SELECT.
-- ma_tx_out is the biggest table by row count in the doc (1.135B rows);
-- one giant INSERT..SELECT would hold a multi-hour transaction with no
-- resume point if it fails partway. Same batching shape as
-- migrate_tx_out_consumed.sh / tx_out_p.sql -- run each chunk, resumable
-- on failure. Batched by tx_out_id (the partition key), not by ma_tx_out's
-- own id.

DO $$
DECLARE
    i integer;
    width bigint := 6000000;
    end_i integer := 80; -- same as above
BEGIN
    FOR i IN 0..end_i LOOP
        RAISE NOTICE 'copying tx_out_id range % to %', i::bigint*width, (i+1)::bigint*width - 1;
        INSERT INTO ma_tx_out_p (id, ident, quantity, tx_out_id)
        SELECT id, ident, quantity, tx_out_id
        FROM ma_tx_out
        WHERE tx_out_id >= i::bigint*width AND tx_out_id < (i+1)::bigint*width;
        COMMIT;
    END LOOP;
END $$;

-- catch anything at/after the premade range (chain tip moved on during copy)
-- -- keep the upper bound (81 below) in sync with end_i+1 above before running.
INSERT INTO ma_tx_out_p (id, ident, quantity, tx_out_id)
SELECT id, ident, quantity, tx_out_id
FROM ma_tx_out
WHERE tx_out_id >= 81::bigint*6000000; -- keep in sync with end_i above

---

SELECT COUNT(*) FROM ma_tx_out;   -- 1135643245
SELECT COUNT(*) FROM ma_tx_out_p; -- 1135643245

---

-- swap in. This needs an ACCESS EXCLUSIVE lock and db-sync must be paused
-- (or briefly blocked) around this -- ma_tx_out is hot-write (every
-- multi-asset output inserts here). Re-run the "catch anything" INSERT
-- above immediately before this block to minimize the gap.

ALTER TABLE IF EXISTS public.ma_tx_out_p
    OWNER to cardano;

BEGIN;

LOCK TABLE ma_tx_out IN ACCESS EXCLUSIVE MODE;

ALTER TABLE ma_tx_out RENAME TO ma_tx_out_old;
ALTER TABLE ma_tx_out_p RENAME TO ma_tx_out;
ALTER SEQUENCE ma_tx_out_id_seq OWNED BY ma_tx_out.id;

COMMIT;

--

REVOKE ALL ON TABLE public.ma_tx_out FROM readonly_users;
GRANT ALL ON TABLE public.ma_tx_out TO cardano;
GRANT SELECT ON TABLE public.ma_tx_out TO readonly_users;

---

-- recreate on the (renamed) partitioned parent -- CREATE INDEX on a
-- partitioned table auto-propagates to every existing + future partition.
--
-- idx_ma_tx_out_tx_out_id is intentionally NOT recreated: the PK
-- (tx_out_id, id) already leads with tx_out_id, so its own btree serves
-- every "WHERE tx_out_id = ..." lookup -- a separate index would just be
-- a duplicate of the PK's index.

CREATE INDEX IF NOT EXISTS idx_ma_tx_out_ident
    ON public.ma_tx_out USING btree (ident ASC NULLS LAST) TABLESPACE fastidx;

--
-- rebuild primary key with different ordering (tx_out_id, id)
-- 1. drop old PK (id, tx_out_id) -- cascades to every partition's own PK automatically
ALTER TABLE ma_tx_out DROP CONSTRAINT ma_tx_out_p_pkey;

-- 2. empty stub index on the parent only -- instant, no data scan (parent itself holds no rows)
-- MUST be UNIQUE to match the per-partition indexes below -- attaching a
-- non-unique parent stub to unique child indexes fails with "the index
-- definitions do not match".
CREATE UNIQUE INDEX ma_tx_out_tx_out_id_id_idx ON ONLY ma_tx_out (tx_out_id, id);

-- 3. build + attach the real index on every partition, one CONCURRENTLY build at a time.
-- generate the statements, then \gexec them (psql-only; run in psql, not a DO block):
SELECT format(
    'CREATE UNIQUE INDEX CONCURRENTLY %I ON %I (tx_out_id, id) TABLESPACE fastidx;',
    c.relname || '_tx_out_id_id_idx', c.relname
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'ma_tx_out'::regclass
ORDER BY c.relname;
\gexec

-- then attach each to the parent stub (fast, catalog-only, safe inside a transaction):
SELECT format(
    'ALTER INDEX ma_tx_out_tx_out_id_id_idx ATTACH PARTITION %I;',
    c.relname || '_tx_out_id_id_idx'
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'ma_tx_out'::regclass
ORDER BY c.relname;
\gexec

-- 4. CORRECTION (found the hard way, live): plain
-- "ADD CONSTRAINT ... PRIMARY KEY (cols)" on the partitioned parent does
-- NOT reuse the attached index, even when fully valid -- confirmed via
-- pg_stat_progress_create_index showing a fresh partitions_total=82 build
-- under ACCESS EXCLUSIVE (a full outage of the table for the duration).
-- "USING INDEX" is unsupported on the partitioned parent directly, but it
-- DOES work per-partition (each partition is a plain table). Reuse
-- happens at the per-partition CONSTRAINT level, not just index
-- attachment -- so add the PK to every partition first, using its
-- already-built index, then the parent pickup is catalog-only:

SELECT format(
    'ALTER TABLE %I ADD CONSTRAINT %I PRIMARY KEY USING INDEX %I;',
    c.relname, c.relname || '_pkey', c.relname || '_tx_out_id_id_idx'
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'ma_tx_out'::regclass
ORDER BY c.relname;
\gexec

-- 5. SECOND CORRECTION (also found live): don't run this. A table can
-- only ever have ONE primary key -- each partition already got its own
-- local PK in step 4, so the parent's attempt to add its own per-partition
-- PK piece for the same table fails outright:
--   ERROR: multiple primary keys for table "ma_tx_out_part_0" are not allowed
-- This isn't a bug to route around -- it's a hard rule. Stop at step 4.
--
-- A parent-level PK label is cosmetic only (\d ma_tx_out showing an
-- inherited "PRIMARY KEY" marker) -- Postgres doesn't require one for
-- partitioning to function, and nothing in this codebase FKs to
-- ma_tx_out.id (confirmed by grep earlier in this project), so there's no
-- functional consumer of it either. Every partition already enforces
-- uniqueness on (tx_out_id, id) via its own real PK constraint from step
-- 4 -- that's the actual goal, already met. Do NOT run:
--
-- ALTER TABLE ma_tx_out ADD CONSTRAINT ma_tx_out_pkey PRIMARY KEY (tx_out_id, id);

--

-- test query planner for partition pruning:

-- the common case (9 of 11 real query sites): filter/join by tx_out_id --
-- should prune to a single partition.
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.ma_tx_out WHERE tx_out_id = 250000000;
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.ma_tx_out_old WHERE tx_out_id = 250000000;

-- the caveat case (asset_utxos.rs / balance_by_stake.rs shape): filter by
-- ident -- expect Append across all partitions, not pruned to one.
EXPLAIN (ANALYZE, BUFFERS)
SELECT maout.* FROM public.ma_tx_out maout
JOIN public.multi_asset ma ON ma.id = maout.ident
WHERE ma.policy = decode('6817db27f1943c68113c8940ec675f3ee3bd2e30e7d9dec41ab95167', 'hex')
  AND ma.name = decode('000de1404f637461766572736532313133','hex');

SELECT COUNT(*) FROM public.multi_asset ma 
WHERE ma.policy = decode('6817db27f1943c68113c8940ec675f3ee3bd2e30e7d9dec41ab95167', 'hex'); -- 367

-- THIRD FINDING (found live, 2026-07-22): block-retraction rollback is
-- slow -- cardano-db's Rollback.hs cascades deletes via
--   WITH deleted AS (DELETE FROM ma_tx_out WHERE id >= $1 RETURNING *)
--   SELECT COUNT(*)::bigint FROM deleted
-- This is the exact same "own key doesn't match filter column" problem as
-- the ident caveat above, just on the write path instead of a read: the
-- PK is (tx_out_id, id), tx_out_id leading, so a plain "id >= $1" can't
-- use that index at all. The DELETE must Append across all 82 partitions,
-- and without an index on id alone, each partition falls back to a full
-- Seq Scan of its own heap -- catastrophic on a 1.1B-row table.
--
-- Fix: add a plain (non-unique -- uniqueness already enforced by the PK)
-- index on id alone. Doesn't eliminate the cross-partition Append (can't --
-- tx_out_id isn't constrained by this query), but turns each partition's
-- contribution from a full heap scan into a cheap index range scan.
-- id and tx_out_id are highly correlated in practice (both assigned in
-- chain-insert order), so most partitions resolve near-instantly via the
-- index -- either "all rows match" or "no rows match," not a slow scan.
--
-- 1. invalid parent-only stub -- instant, no data scan
CREATE INDEX idx_ma_tx_out_id ON ONLY public.ma_tx_out (id);

-- 2. build the real index on every partition, one CONCURRENTLY build at a time
SELECT format(
    'CREATE INDEX CONCURRENTLY %I ON %I (id);',
    c.relname || '_id_idx', c.relname
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'ma_tx_out'::regclass
ORDER BY c.relname;
\gexec

-- 3. attach each
SELECT format(
    'ALTER INDEX idx_ma_tx_out_id ATTACH PARTITION %I;',
    c.relname || '_id_idx'
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'ma_tx_out'::regclass
ORDER BY c.relname;
\gexec

-- 4. confirm
SELECT indexrelid::regclass, indisvalid
FROM pg_index WHERE indexrelid = 'idx_ma_tx_out_id'::regclass;
SELECT count(*) FROM pg_inherits WHERE inhparent = 'idx_ma_tx_out_id'::regclass; -- must read 82

-- 5. verify the actual rollback shape now uses the new index per
-- partition instead of Seq Scan -- wrapped in BEGIN/ROLLBACK so it's safe
-- to run against live data, no rows actually removed.
BEGIN;
EXPLAIN (ANALYZE, BUFFERS)
WITH deleted AS (
    DELETE FROM ma_tx_out WHERE id >= (SELECT MAX(id) - 10 FROM ma_tx_out) RETURNING *
)
SELECT COUNT(*)::bigint FROM deleted;
ROLLBACK;
