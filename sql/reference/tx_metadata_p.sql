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
-- "QUERY PLAN"
-- "Gather  (cost=1363844.52..5189396.52 rows=12386 width=162) (actual time=2873.706..15503.708 rows=12866 loops=1)"
-- "  Workers Planned: 4"
-- "  Workers Launched: 4"
-- "  Buffers: shared hit=1163926 read=3304906 dirtied=464"
-- "  ->  Parallel Hash Join  (cost=1362844.52..5187157.92 rows=3096 width=162) (actual time=12878.418..15387.387 rows=2573 loops=5)"
-- "        Hash Cond: (tm.tx_id = tx.id)"
-- "        Buffers: shared hit=1163926 read=3304906 dirtied=464"
-- "        ->  Parallel Append  (cost=0.42..3805049.39 rows=5133740 width=163) (actual time=7.828..12349.612 rows=4117229 loops=5)"
-- "              Buffers: shared hit=508 read=3303328"
-- "              ->  Parallel Index Scan using tx_metadata_part_3_tx_id_key_idx on tx_metadata_part_3 tm_4  (cost=0.42..34135.78 rows=4067 width=435) (actual time=0.369..453.293 rows=10544 loops=1)"
-- "                    Index Cond: ((key)::numeric = '674'::numeric)"
-- "                    Buffers: shared hit=259 read=10097"
-- "              ->  Parallel Index Scan using tx_metadata_part_2_tx_id_key_idx on tx_metadata_part_2 tm_3  (cost=0.42..25890.48 rows=2365 width=916) (actual time=0.539..447.797 rows=5150 loops=1)"
-- "                    Index Cond: ((key)::numeric = '674'::numeric)"
-- "                    Buffers: shared hit=21 read=7228"
-- "              ->  Parallel Index Scan using tx_metadata_part_1_tx_id_key_idx on tx_metadata_part_1 tm_2  (cost=0.42..10683.56 rows=269 width=674) (actual time=24.040..113.331 rows=589 loops=1)"
-- "                    Index Cond: ((key)::numeric = '674'::numeric)"
-- "                    Buffers: shared hit=2 read=2183"
-- "              ->  Parallel Index Scan using tx_metadata_part_0_tx_id_key_idx on tx_metadata_part_0 tm_1  (cost=0.42..2142.00 rows=3 width=468) (actual time=13.696..13.696 rows=0 loops=1)"
-- "                    Index Cond: ((key)::numeric = '674'::numeric)"
-- "                    Buffers: shared hit=1 read=357"
-- "              ->  Parallel Seq Scan on tx_metadata_part_8 tm_9  (cost=0.00..423879.75 rows=159566 width=168) (actual time=0.237..5928.908 rows=636099 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 14394504"
-- "                    Buffers: shared read=376838"
-- "              ->  Parallel Seq Scan on tx_metadata_part_9 tm_10  (cost=0.00..392825.18 rows=151738 width=173) (actual time=0.248..5397.383 rows=614915 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 13100517"
-- "                    Buffers: shared read=350074"
-- "              ->  Parallel Seq Scan on tx_metadata_part_7 tm_8  (cost=0.00..370283.29 rows=141928 width=164) (actual time=0.271..5268.997 rows=577964 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 12889647"
-- "                    Buffers: shared read=328143"
-- "              ->  Parallel Seq Scan on tx_metadata_part_10 tm_11  (cost=0.00..344819.22 rows=285841 width=168) (actual time=0.249..4968.481 rows=1116128 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 11233752"
-- "                    Buffers: shared read=306206"
-- "              ->  Parallel Seq Scan on tx_metadata_part_12 tm_13  (cost=0.00..294810.66 rows=407548 width=157) (actual time=0.392..4957.812 rows=1665361 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 9535892"
-- "                    Buffers: shared read=259806"
-- "              ->  Parallel Seq Scan on tx_metadata_part_11 tm_12  (cost=0.00..255071.05 rows=559350 width=156) (actual time=0.276..4418.068 rows=2301709 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 7333801"
-- "                    Buffers: shared read=224938"
-- "              ->  Parallel Seq Scan on tx_metadata_part_13 tm_14  (cost=0.00..252387.98 rows=459158 width=158) (actual time=0.252..4389.266 rows=1831860 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 7559457"
-- "                    Buffers: shared read=223085"
-- "              ->  Parallel Seq Scan on tx_metadata_part_6 tm_7  (cost=0.00..218959.96 rows=128833 width=160) (actual time=0.265..4015.333 rows=513218 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 7606088"
-- "                    Buffers: shared read=193639"
-- "              ->  Parallel Seq Scan on tx_metadata_part_5 tm_6  (cost=0.00..200391.37 rows=134876 width=153) (actual time=0.233..2069.080 rows=267670 loops=2)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 3546062"
-- "                    Buffers: shared read=176612"
-- "              ->  Parallel Seq Scan on tx_metadata_part_14 tm_15  (cost=0.00..188731.21 rows=444031 width=160) (actual time=0.190..677.825 rows=348934 loops=5)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 1051694"
-- "                    Buffers: shared read=166816"
-- "              ->  Parallel Seq Scan on tx_metadata_part_15 tm_16  (cost=0.00..167762.04 rows=493928 width=161) (actual time=0.202..1594.899 rows=983597 loops=2)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 2102183"
-- "                    Buffers: shared read=148474"
-- "              ->  Parallel Seq Scan on tx_metadata_part_4 tm_5  (cost=0.00..157219.80 rows=83351 width=168) (actual time=0.218..1168.436 rows=172416 loops=2)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 2640712"
-- "                    Buffers: shared read=139650"
-- "              ->  Parallel Seq Scan on tx_metadata_part_16 tm_17  (cost=0.00..116874.33 rows=402889 width=156) (actual time=0.913..1821.341 rows=1600038 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 2823054"
-- "                    Buffers: shared read=103049"
-- "              ->  Parallel Seq Scan on tx_metadata_part_17 tm_18  (cost=0.00..96206.27 rows=394918 width=160) (actual time=0.233..1553.405 rows=1587090 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 1984311"
-- "                    Buffers: shared read=85063"
-- "              ->  Parallel Seq Scan on tx_metadata_part_19 tm_20  (cost=0.00..95476.34 rows=353680 width=173) (actual time=0.230..1422.500 rows=1419821 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 1951895"
-- "                    Buffers: shared read=84951"
-- "              ->  Parallel Seq Scan on tx_metadata_part_18 tm_19  (cost=0.00..91424.17 rows=369083 width=160) (actual time=0.304..1756.243 rows=1479726 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 1924207"
-- "                    Buffers: shared hit=225 read=80555"
-- "              ->  Parallel Seq Scan on tx_metadata_part_20 tm_21  (cost=0.00..39406.25 rows=159048 width=204) (actual time=0.233..575.329 rows=633899 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "                    Rows Removed by Filter: 596207"
-- "                    Buffers: shared read=35564"
-- "              ->  Parallel Seq Scan on tx_metadata_part_21 tm_22  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.000 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_22 tm_23  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.001 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_23 tm_24  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.000 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_24 tm_25  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.000 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_25 tm_26  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.000 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_26 tm_27  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.000 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_27 tm_28  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.001 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_28 tm_29  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.000 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_29 tm_30  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.000 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_30 tm_31  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.000 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_31 tm_32  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.000 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_32 tm_33  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.000 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_33 tm_34  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.000 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_34 tm_35  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.000 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_35 tm_36  (cost=0.00..0.00 rows=1 width=112) (actual time=0.001..0.001 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_36 tm_37  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.001 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_37 tm_38  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.001 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_38 tm_39  (cost=0.00..0.00 rows=1 width=112) (actual time=0.000..0.000 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "              ->  Parallel Seq Scan on tx_metadata_part_default tm_40  (cost=0.00..0.00 rows=1 width=112) (actual time=0.001..0.001 rows=0 loops=1)"
-- "                    Filter: ((key)::numeric = '674'::numeric)"
-- "        ->  Parallel Hash  (cost=1362459.27..1362459.27 rows=30786 width=8) (actual time=2121.887..2121.912 rows=11581 loops=5)"
-- "              Buckets: 131072  Batches: 1  Memory Usage: 3360kB"
-- "              Buffers: shared hit=1163294 read=1578 dirtied=464"
-- "              ->  Nested Loop  (cost=178.02..1362459.27 rows=30786 width=8) (actual time=1684.287..2114.136 rows=11581 loops=5)"
-- "                    Buffers: shared hit=1163294 read=1578 dirtied=464"
-- "                    ->  Parallel Bitmap Heap Scan on block b  (cost=177.59..29451.03 rows=3461 width=8) (actual time=923.586..928.308 rows=2285 loops=5)"
-- "                          Recheck Cond: ((""time"" >= (now() - '3 days'::interval)) AND (""time"" < now()))"
-- "                          Heap Blocks: exact=198"
-- "                          Buffers: shared hit=7 read=388 dirtied=119"
-- "                          ->  Bitmap Index Scan on idx_block_time  (cost=0.00..175.51 rows=8307 width=0) (actual time=942.560..942.561 rows=11475 loops=1)"
-- "                                Index Cond: ((""time"" >= (now() - '3 days'::interval)) AND (""time"" < now()))"
-- "                                Buffers: shared hit=6 read=31"
-- "                    ->  Append  (cost=0.43..368.73 rows=1642 width=16) (actual time=0.488..0.517 rows=5 loops=11424)"
-- "                          Buffers: shared hit=1163287 read=1190 dirtied=345"
-- "                          ->  Index Scan using tx_part_0_block_id_idx on tx_part_0 tx_1  (cost=0.43..8.06 rows=22 width=16) (actual time=0.003..0.003 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_1_block_id_idx on tx_part_1 tx_2  (cost=0.43..12.29 rows=61 width=16) (actual time=0.005..0.005 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_2_block_id_idx on tx_part_2 tx_3  (cost=0.43..12.99 rows=101 width=16) (actual time=0.004..0.004 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_3_block_id_idx on tx_part_3 tx_4  (cost=0.43..17.05 rows=142 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_4_block_id_idx on tx_part_4 tx_5  (cost=0.43..16.56 rows=114 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_5_block_id_idx on tx_part_5 tx_6  (cost=0.43..12.97 rows=100 width=16) (actual time=0.002..0.002 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_6_block_id_idx on tx_part_6 tx_7  (cost=0.43..12.86 rows=94 width=16) (actual time=0.004..0.004 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_7_block_id_idx on tx_part_7 tx_8  (cost=0.43..12.67 rows=83 width=16) (actual time=0.003..0.003 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_8_block_id_idx on tx_part_8 tx_9  (cost=0.43..12.60 rows=79 width=16) (actual time=0.003..0.003 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_9_block_id_idx on tx_part_9 tx_10  (cost=0.43..12.69 rows=84 width=16) (actual time=0.005..0.005 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_10_block_id_idx on tx_part_10 tx_11  (cost=0.43..12.53 rows=75 width=16) (actual time=0.004..0.004 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_11_block_id_idx on tx_part_11 tx_12  (cost=0.43..12.64 rows=81 width=16) (actual time=0.003..0.003 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_12_block_id_idx on tx_part_12 tx_13  (cost=0.43..12.43 rows=69 width=16) (actual time=0.003..0.003 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_13_block_id_idx on tx_part_13 tx_14  (cost=0.43..12.66 rows=82 width=16) (actual time=0.002..0.002 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_14_block_id_idx on tx_part_14 tx_15  (cost=0.43..12.52 rows=74 width=16) (actual time=0.002..0.002 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_15_block_id_idx on tx_part_15 tx_16  (cost=0.43..12.31 rows=62 width=16) (actual time=0.002..0.002 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_16_block_id_idx on tx_part_16 tx_17  (cost=0.43..12.68 rows=84 width=16) (actual time=0.003..0.003 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_17_block_id_idx on tx_part_17 tx_18  (cost=0.43..12.61 rows=80 width=16) (actual time=0.002..0.002 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_18_block_id_idx on tx_part_18 tx_19  (cost=0.43..8.56 rows=52 width=16) (actual time=0.003..0.003 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_19_block_id_idx on tx_part_19 tx_20  (cost=0.43..8.45 rows=46 width=16) (actual time=0.003..0.003 rows=0 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=34273 read=3"
-- "                          ->  Index Scan using tx_part_20_block_id_idx on tx_part_20 tx_21  (cost=0.43..7.80 rows=19 width=16) (actual time=0.123..0.125 rows=5 loops=11424)"
-- "                                Index Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=43715 read=1130 dirtied=345"
-- "                          ->  Bitmap Heap Scan on tx_part_21 tx_22  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_21_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_22 tx_23  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_22_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_23 tx_24  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_23_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_24 tx_25  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_24_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_25 tx_26  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_25_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_26 tx_27  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_26_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_27 tx_28  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_27_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_28 tx_29  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_28_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_29 tx_30  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_29_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_30 tx_31  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_30_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_31 tx_32  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_31_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_32 tx_33  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_32_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_33 tx_34  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_33_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_34 tx_35  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_34_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_35 tx_36  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_35_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_36 tx_37  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_36_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_37 tx_38  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_37_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_38 tx_39  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_38_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "                          ->  Bitmap Heap Scan on tx_part_default tx_40  (cost=0.16..5.51 rows=2 width=16) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                Recheck Cond: (block_id = b.id)"
-- "                                Buffers: shared hit=22848"
-- "                                ->  Bitmap Index Scan on tx_part_default_block_id_idx  (cost=0.00..0.16 rows=2 width=0) (actual time=0.001..0.001 rows=0 loops=11424)"
-- "                                      Index Cond: (block_id = b.id)"
-- "                                      Buffers: shared hit=22848"
-- "Planning:"
-- "  Buffers: shared hit=4779 read=260 dirtied=9"
-- "Planning Time: 2726.487 ms"
-- "JIT:"
-- "  Functions: 1450"
-- "  Options: Inlining true, Optimization true, Expressions true, Deforming true"
-- "  Timing: Generation 53.574 ms, Inlining 460.343 ms, Optimization 1982.997 ms, Emission 1833.995 ms, Total 4330.908 ms"
-- "Execution Time: 15512.497 ms"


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
