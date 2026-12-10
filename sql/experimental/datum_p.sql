-- partition table public.datum
--
-- Per plan_tx_partitioning.md: "own-id" range partitioning (lower-risk
-- path), same as tx_out_p.sql/tx_p.sql -- datum was already on the
-- own-id candidate list (block/tx/tx_out/tx_in/datum) in the doc's
-- Recommendation section, and sized in the "Real numbers" table (41.6G
-- total, 37.8G table, 3.83G indexes, 2026-07-11 reading).
--
-- NOT join-column partitioning by tx_id, unlike ma_tx_out. Checked against
-- every query site in
-- ../code_blockchain-applied_com__BCA__api_blockchain-applied_com.git:
-- 8 of 9 hits join `datum` via `d.id = ...inline_datum_id` (own id) --
-- asset_utxos.rs:96, utxos_by_stake.rs:81, utxo_by_outref.rs:56,
-- utxos.rs:127, tx.rs:137,169, txview.rs:340,360. The 9th (datum.rs:101)
-- filters by d.hash (unique, single row) then joins tx.id = d.tx_id in
-- the direction FROM the already-found row -- that's tx's own PK doing
-- the work, not an index on datum.tx_id. This is the mirror image of the
-- ma_tx_out finding: there, tx_out_id was the real join key: here, id is.
--
-- CONSEQUENCE: no PK-inversion trick like ma_tx_out's (tx_out_id, id).
-- Partition key is id, so the PK is just PRIMARY KEY (id) -- a single
-- column, nothing to reorder. idx_datum_tx_id is NOT made redundant by
-- the PK (unlike idx_ma_tx_out_tx_out_id, which overlapped the reordered
-- PK) -- it may simply not be needed at all: nothing in the 9 real query
-- sites, Rollback.hs, or Cache/Types.hs filters datum by tx_id as a
-- predicate. Kept below rather than dropped blind -- confirm first with:
--   SELECT idx_scan FROM pg_stat_user_indexes WHERE indexrelname = 'idx_datum_tx_id';
-- If idx_scan is 0 (or stays 0 for a while after this migration), drop it.
--
-- CARRIED OVER EITHER WAY: unique_datum(hash) must become (hash, id) once
-- id is the partition key -- partitioned tables require every unique
-- constraint to include the partition key column. This loosens the
-- guarantee the same way unique_txout did for tx_out_p.sql: two datum
-- rows with the same hash content in different id-partitions would no
-- longer be caught by the DB -- same risk already accepted there,
-- consistent tradeoff of the own-id approach whenever the existing unique
-- constraint's columns don't already include the partition key.

---

-- run first, fill in below:
SELECT MIN(id), MAX(id) FROM public.datum; 
"min"	"max"
1	35650903

---

-- this did not work as the unique constraint cannot be a compound index
-- CREATE TABLE datum_p (
--     id bigint NOT NULL DEFAULT nextval('datum_id_seq'::regclass),
--     hash hash32type NOT NULL,
--     tx_id bigint NOT NULL,
--     value jsonb NULL,
--     bytes bytea NOT NULL,
--     CONSTRAINT datum_p_pkey PRIMARY KEY (id),
--     -- id appended: partitioned tables require every unique constraint
--     -- to include the partition key column. See header -- this loosens
--     -- the hash-uniqueness guarantee across partitions, same as tx_out.
--     CONSTRAINT unique_datum_p UNIQUE (hash, id)
-- ) PARTITION BY RANGE (id);

---

-- fixed-width partitions -- adjust WIDTH/END_I once MIN/MAX(id) above is
-- known. No cross-table bound-matching requirement here (unlike
-- ma_tx_out_p.sql, which had to mirror tx_out_p.sql exactly for
-- partitionwise-join alignment) -- datum isn't join-partitioned against
-- anything, so pick width freely based on datum's own id range.

DO $$
DECLARE
    i integer;
    width bigint := 3000000;
    end_i integer := 29; -- ceil(MAX(id) / width) -- 30 partitions, 90M ceiling vs MAX(id)=35,650,903
BEGIN
    FOR i IN 0..end_i LOOP
        EXECUTE format(
            'CREATE TABLE datum_part_%s
             PARTITION OF datum_p
             FOR VALUES FROM (%s) TO (%s)',
            i, i::bigint * width, (i+1)::bigint * width
        );
        -- carry over the same autovacuum tuning datum has, if any --
        -- migration-4-0010 did NOT set overrides for datum (only block,
        -- tx, tx_out, tx_in, ma_tx_out, ma_tx_mint, redeemer) -- included
        -- here anyway for consistency with the other _p.sql files, since
        -- datum is in the same size tier as redeemer per the doc.
        EXECUTE format(
            'ALTER TABLE datum_part_%s SET (
                autovacuum_analyze_scale_factor = 0.01,
                autovacuum_analyze_threshold = 2000,
                autovacuum_vacuum_cost_limit = 2000
            )', i
        );
    END LOOP;
END $$;

CREATE TABLE datum_part_default
PARTITION OF datum_p DEFAULT;
-- monitor this one: rows here (ids beyond end_i*width, i.e. new chain tip
-- inserts once this table is live) get none of the partition-pruning
-- benefit. Premake more partitions ahead of chain tip before swapping in,
-- same caveat as pg_partman's p_premake in the doc.

ALTER TABLE datum_part_default SET (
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
    WHERE inhparent = 'datum_p'::regclass
  LOOP
    EXECUTE format('ALTER TABLE %s OWNER TO cardano', r.child);
  END LOOP;
END $$;

---

-- Data copy, batched per partition width -- NOT a single INSERT...SELECT.
-- Same reasoning as tx_out_p.sql/tx_p.sql: no resume point if a giant
-- single INSERT fails partway. Same batching shape as
-- migrate_tx_out_consumed.sh -- run each chunk, resumable on failure.

DO $$
DECLARE
    i integer;
    width bigint := 3000000;
    end_i integer := 29; -- same as above
BEGIN
    FOR i IN 0..end_i LOOP
        RAISE NOTICE 'copying id range % to %', i::bigint*width, (i+1)::bigint*width - 1;
        INSERT INTO datum_p (id, hash, tx_id, value, bytes)
        SELECT id, hash, tx_id, value, bytes
        FROM datum
        WHERE id >= i::bigint*width AND id < (i+1)::bigint*width;
        COMMIT;
    END LOOP;
END $$;

-- catch anything at/after the premade range (chain tip moved on during copy)
-- -- keep the upper bound (41 below) in sync with end_i+1 above before running.
INSERT INTO datum_p (id, hash, tx_id, value, bytes)
SELECT id, hash, tx_id, value, bytes
FROM datum
WHERE id >= 30::bigint*3000000; -- keep in sync with end_i above

---

SELECT COUNT(*) FROM datum;   -- 35310179
SELECT COUNT(*) FROM datum_p; -- 35310179

---

-- swap in. This needs an ACCESS EXCLUSIVE lock and db-sync must be paused
-- (or briefly blocked) around this -- datum is hot-write (every Plutus
-- datum/inline-datum output inserts here). Re-run the "catch anything"
-- INSERT above immediately before this block to minimize the gap.

ALTER TABLE IF EXISTS public.datum_p
    OWNER to cardano;

BEGIN;

LOCK TABLE datum IN ACCESS EXCLUSIVE MODE;

ALTER TABLE datum RENAME TO datum_old;
ALTER TABLE datum_p RENAME TO datum;
ALTER SEQUENCE datum_id_seq OWNED BY datum.id;

COMMIT;

--

REVOKE ALL ON TABLE public.datum FROM readonly_users;
GRANT ALL ON TABLE public.datum TO cardano;
GRANT SELECT ON TABLE public.datum TO readonly_users;

---

-- recreate on the (renamed) partitioned parent -- CREATE INDEX on a
-- partitioned table auto-propagates to every existing + future partition.
--
-- idx_datum_tx_id kept for now -- see header. Confirm idx_scan stays at 0
-- for a while post-migration before dropping it.

CREATE INDEX IF NOT EXISTS idx_datum_tx_id
    ON public.datum USING btree (tx_id ASC NULLS LAST) TABLESPACE fastidx;

---
-- find views that refer to 'datum', renamed 'datum_old'
SELECT DISTINCT dependent_ns.nspname AS schema, dependent_view.relname AS view_name
FROM pg_depend
JOIN pg_rewrite ON pg_depend.objid = pg_rewrite.oid
JOIN pg_class AS dependent_view ON pg_rewrite.ev_class = dependent_view.oid
JOIN pg_class AS source_table ON pg_depend.refobjid = source_table.oid
JOIN pg_namespace dependent_ns ON dependent_ns.oid = dependent_view.relnamespace
WHERE source_table.relname = 'datum_old'
  AND dependent_view.relkind = 'v';

---

-- test query planner for partition pruning:

-- the real access pattern (8 of 9 query sites): lookup by own id --
-- should prune to a single partition.
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.datum WHERE id = 25000000;
-- "Index Scan using datum_part_8_pkey on datum_part_8 datum  (cost=0.43..8.45 rows=1 width=1226) (actual time=0.026..0.028 rows=1 loops=1)"
-- "  Index Cond: (id = 25000000)"
-- "  Buffers: shared hit=4"
-- "Planning Time: 0.157 ms"
-- "Execution Time: 0.048 ms"

EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.datum_old WHERE id = 25000000;
-- "Index Scan using ""datum_pkey-old"" on datum_old  (cost=0.56..8.58 rows=1 width=1064) (actual time=0.027..0.029 rows=1 loops=1)"
-- "  Index Cond: (id = 25000000)"
-- "  Buffers: shared hit=5"
-- "Planning Time: 0.097 ms"
-- "Execution Time: 0.049 ms"

-- the one tx_id-touching site (datum.rs): filter by hash, not tx_id --
-- unique index handles this regardless of partitioning, single row either way.
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.datum WHERE hash = decode('3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d', 'hex');
-- "Append  (cost=0.56..103.03 rows=31 width=481) (actual time=0.259..0.338 rows=1 loops=1)"
-- "  Buffers: shared hit=49"
-- "  ->  Index Scan using datum_part_0_hash_id_key on datum_part_0 datum_1  (cost=0.56..8.57 rows=1 width=709) (actual time=0.022..0.022 rows=0 loops=1)"
-- "        Index Cond: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "        Buffers: shared hit=4"
-- "  ->  Index Scan using datum_part_1_hash_id_key on datum_part_1 datum_2  (cost=0.56..8.57 rows=1 width=974) (actual time=0.012..0.012 rows=0 loops=1)"
-- "        Index Cond: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "        Buffers: shared hit=4"
-- "  ->  Index Scan using datum_part_2_hash_id_key on datum_part_2 datum_3  (cost=0.56..8.57 rows=1 width=1167) (actual time=0.011..0.011 rows=0 loops=1)"
-- "        Index Cond: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "        Buffers: shared hit=4"
-- "  ->  Index Scan using datum_part_3_hash_id_key on datum_part_3 datum_4  (cost=0.56..8.57 rows=1 width=1175) (actual time=0.011..0.011 rows=0 loops=1)"
-- "        Index Cond: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "        Buffers: shared hit=4"
-- "  ->  Index Scan using datum_part_4_hash_id_key on datum_part_4 datum_5  (cost=0.56..8.57 rows=1 width=1089) (actual time=0.011..0.011 rows=0 loops=1)"
-- "        Index Cond: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "        Buffers: shared hit=4"
-- "  ->  Index Scan using datum_part_5_hash_id_key on datum_part_5 datum_6  (cost=0.56..8.57 rows=1 width=1106) (actual time=0.012..0.012 rows=0 loops=1)"
-- "        Index Cond: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "        Buffers: shared hit=4"
-- "  ->  Index Scan using datum_part_6_hash_id_key on datum_part_6 datum_7  (cost=0.56..8.57 rows=1 width=1090) (actual time=0.092..0.092 rows=0 loops=1)"
-- "        Index Cond: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "        Buffers: shared hit=4"
-- "  ->  Index Scan using datum_part_7_hash_id_key on datum_part_7 datum_8  (cost=0.56..8.57 rows=1 width=1093) (actual time=0.015..0.015 rows=0 loops=1)"
-- "        Index Cond: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "        Buffers: shared hit=4"
-- "  ->  Index Scan using datum_part_8_hash_id_key on datum_part_8 datum_9  (cost=0.56..8.57 rows=1 width=1226) (actual time=0.012..0.013 rows=0 loops=1)"
-- "        Index Cond: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "        Buffers: shared hit=4"
-- "  ->  Index Scan using datum_part_9_hash_id_key on datum_part_9 datum_10  (cost=0.56..8.57 rows=1 width=1093) (actual time=0.023..0.023 rows=0 loops=1)"
-- "        Index Cond: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "        Buffers: shared hit=4"
-- "  ->  Index Scan using datum_part_10_hash_id_key on datum_part_10 datum_11  (cost=0.56..8.57 rows=1 width=1056) (actual time=0.014..0.014 rows=0 loops=1)"
-- "        Index Cond: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "        Buffers: shared hit=4"
-- "  ->  Index Scan using datum_part_11_hash_id_key on datum_part_11 datum_12  (cost=0.56..8.57 rows=1 width=1015) (actual time=0.020..0.021 rows=1 loops=1)"
-- "        Index Cond: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "        Buffers: shared hit=5"
-- "  ->  Seq Scan on datum_part_12 datum_13  (cost=0.00..0.00 rows=1 width=112) (actual time=0.006..0.007 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_13 datum_14  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_14 datum_15  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_15 datum_16  (cost=0.00..0.00 rows=1 width=112) (actual time=0.004..0.004 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_16 datum_17  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_17 datum_18  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_18 datum_19  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_19 datum_20  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_20 datum_21  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_21 datum_22  (cost=0.00..0.00 rows=1 width=112) (actual time=0.007..0.007 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_22 datum_23  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_23 datum_24  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_24 datum_25  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_25 datum_26  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_26 datum_27  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_27 datum_28  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_28 datum_29  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_29 datum_30  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "  ->  Seq Scan on datum_part_default datum_31  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: ((hash)::bytea = '\x3b0d6697e4cb8b190f5a0c2aefb4fe26cae6444ce77cc49ecf615e98ed88f88d'::bytea)"
-- "Planning:"
-- "  Buffers: shared hit=57"
-- "Planning Time: 1.329 ms"
-- "Execution Time: 0.462 ms"

-- confirm tx_id alone (no real query site does this, but worth knowing
-- the cost if one ever does) -- expect Append across all partitions,
-- same shape as the ma_tx_out/policy-only caveat.
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.datum WHERE tx_id = 200000000;
-- "Append  (cost=0.43..107.74 rows=85 width=862) (actual time=0.147..0.169 rows=0 loops=1)"
-- "  Buffers: shared hit=36"
-- "  ->  Index Scan using datum_part_0_tx_id_idx on datum_part_0 datum_1  (cost=0.43..8.48 rows=3 width=709) (actual time=0.017..0.017 rows=0 loops=1)"
-- "        Index Cond: (tx_id = 200000000)"
-- "        Buffers: shared hit=3"
-- "  ->  Index Scan using datum_part_1_tx_id_idx on datum_part_1 datum_2  (cost=0.43..8.45 rows=1 width=974) (actual time=0.008..0.008 rows=0 loops=1)"
-- "        Index Cond: (tx_id = 200000000)"
-- "        Buffers: shared hit=3"
-- "  ->  Index Scan using datum_part_2_tx_id_idx on datum_part_2 datum_3  (cost=0.43..8.47 rows=2 width=1167) (actual time=0.008..0.008 rows=0 loops=1)"
-- "        Index Cond: (tx_id = 200000000)"
-- "        Buffers: shared hit=3"
-- "  ->  Index Scan using datum_part_3_tx_id_idx on datum_part_3 datum_4  (cost=0.43..8.47 rows=2 width=1175) (actual time=0.007..0.007 rows=0 loops=1)"
-- "        Index Cond: (tx_id = 200000000)"
-- "        Buffers: shared hit=3"
-- "  ->  Index Scan using datum_part_4_tx_id_idx on datum_part_4 datum_5  (cost=0.43..8.52 rows=5 width=1089) (actual time=0.007..0.007 rows=0 loops=1)"
-- "        Index Cond: (tx_id = 200000000)"
-- "        Buffers: shared hit=3"
-- "  ->  Index Scan using datum_part_5_tx_id_idx on datum_part_5 datum_6  (cost=0.43..9.57 rows=8 width=1106) (actual time=0.006..0.007 rows=0 loops=1)"
-- "        Index Cond: (tx_id = 200000000)"
-- "        Buffers: shared hit=3"
-- "  ->  Index Scan using datum_part_6_tx_id_idx on datum_part_6 datum_7  (cost=0.43..9.59 rows=9 width=1090) (actual time=0.008..0.008 rows=0 loops=1)"
-- "        Index Cond: (tx_id = 200000000)"
-- "        Buffers: shared hit=3"
-- "  ->  Index Scan using datum_part_7_tx_id_idx on datum_part_7 datum_8  (cost=0.43..9.57 rows=8 width=1093) (actual time=0.006..0.006 rows=0 loops=1)"
-- "        Index Cond: (tx_id = 200000000)"
-- "        Buffers: shared hit=3"
-- "  ->  Index Scan using datum_part_8_tx_id_idx on datum_part_8 datum_9  (cost=0.43..8.52 rows=5 width=1226) (actual time=0.006..0.006 rows=0 loops=1)"
-- "        Index Cond: (tx_id = 200000000)"
-- "        Buffers: shared hit=3"
-- "  ->  Index Scan using datum_part_9_tx_id_idx on datum_part_9 datum_10  (cost=0.43..9.57 rows=8 width=1093) (actual time=0.007..0.007 rows=0 loops=1)"
-- "        Index Cond: (tx_id = 200000000)"
-- "        Buffers: shared hit=3"
-- "  ->  Index Scan using datum_part_10_tx_id_idx on datum_part_10 datum_11  (cost=0.43..9.57 rows=8 width=1056) (actual time=0.007..0.007 rows=0 loops=1)"
-- "        Index Cond: (tx_id = 200000000)"
-- "        Buffers: shared hit=3"
-- "  ->  Index Scan using datum_part_11_tx_id_idx on datum_part_11 datum_12  (cost=0.43..8.55 rows=7 width=1015) (actual time=0.007..0.007 rows=0 loops=1)"
-- "        Index Cond: (tx_id = 200000000)"
-- "        Buffers: shared hit=3"
-- "  ->  Seq Scan on datum_part_12 datum_13  (cost=0.00..0.00 rows=1 width=112) (actual time=0.005..0.006 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_13 datum_14  (cost=0.00..0.00 rows=1 width=112) (actual time=0.002..0.002 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_14 datum_15  (cost=0.00..0.00 rows=1 width=112) (actual time=0.002..0.002 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_15 datum_16  (cost=0.00..0.00 rows=1 width=112) (actual time=0.003..0.003 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_16 datum_17  (cost=0.00..0.00 rows=1 width=112) (actual time=0.002..0.002 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_17 datum_18  (cost=0.00..0.00 rows=1 width=112) (actual time=0.002..0.002 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_18 datum_19  (cost=0.00..0.00 rows=1 width=112) (actual time=0.002..0.002 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_19 datum_20  (cost=0.00..0.00 rows=1 width=112) (actual time=0.002..0.002 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_20 datum_21  (cost=0.00..0.00 rows=1 width=112) (actual time=0.002..0.002 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_21 datum_22  (cost=0.00..0.00 rows=1 width=112) (actual time=0.005..0.005 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_22 datum_23  (cost=0.00..0.00 rows=1 width=112) (actual time=0.002..0.002 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_23 datum_24  (cost=0.00..0.00 rows=1 width=112) (actual time=0.002..0.002 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_24 datum_25  (cost=0.00..0.00 rows=1 width=112) (actual time=0.002..0.002 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_25 datum_26  (cost=0.00..0.00 rows=1 width=112) (actual time=0.002..0.002 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_26 datum_27  (cost=0.00..0.00 rows=1 width=112) (actual time=0.002..0.002 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_27 datum_28  (cost=0.00..0.00 rows=1 width=112) (actual time=0.002..0.002 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_28 datum_29  (cost=0.00..0.00 rows=1 width=112) (actual time=0.002..0.002 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_29 datum_30  (cost=0.00..0.00 rows=1 width=112) (actual time=0.002..0.002 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "  ->  Seq Scan on datum_part_default datum_31  (cost=0.00..0.00 rows=1 width=112) (actual time=0.002..0.002 rows=0 loops=1)"
-- "        Filter: (tx_id = 200000000)"
-- "Planning:"
-- "  Buffers: shared hit=57"
-- "Planning Time: 1.328 ms"
-- "Execution Time: 0.292 ms"
