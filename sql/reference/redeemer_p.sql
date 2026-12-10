-- partition table public.redeemer
--
-- Per plan_tx_partitioning.md: "own-id" range partitioning (lower-risk
-- path), same as tx_out_p.sql/tx_p.sql/datum_p.sql/tx_in_p.sql. Sized in
-- the "Real numbers" table: 9.6G total, 7.0G table, 2.6G indexes,
-- 59,240,440 rows (2026-07-11 reading).
--
-- Unlike ma_tx_out/tx_metadata, there is NO real query evidence favoring
-- any join-column choice here: grepped every endpoint in
-- ../code_blockchain-applied_com__BCA__api_blockchain-applied_com.git --
-- zero SQL sites touch `redeemer` at all (the only hits are unrelated
-- comments in tx_evaluate.rs about Ogmios's evaluateTransaction). This is
-- a pure insert/rollback workload table (Plutus script execution cost
-- records), same shape as tx_in's ambiguous case but with no read
-- evidence at all rather than a 2-vs-5 split. Own-id is the right default
-- absent any join-column signal, matching tx_out/tx/tx_in/datum.
--
-- No PK/unique blocker: unique_redeemer(tx_id, purpose, index) was
-- already dropped entirely (migration-2-0021-20221019) and never
-- re-added. All four FKs into redeemer.id (tx_in, stake_deregistration,
-- delegation, withdrawal) already dropped too (migration-2-0022-20221020)
-- -- zero ripple regardless of partition key choice.
-- PK is a plain PRIMARY KEY (id) -- partition key already alone, nothing
-- to invert. idx_redeemer_tx_id and redeemer_redeemer_data_id_idx both
-- stay -- neither is made redundant by a single-column id PK, and neither
-- gets pruning benefit from own-id partitioning either (same honest
-- tradeoff as tx_in: locality win only, no query-pruning promised).

---

-- run first, fill in below:
SELECT MIN(id), MAX(id) FROM public.redeemer; -- MIN expected 1, MAX: 59971959

---

CREATE TABLE redeemer_p (
    id bigint NOT NULL DEFAULT nextval('redeemer_id_seq'::regclass),
    tx_id bigint NOT NULL,
    unit_mem word63type NOT NULL,
    unit_steps word63type NOT NULL,
    fee lovelace NULL,
    purpose scriptpurposetype NOT NULL,
    index word31type NOT NULL,
    script_hash hash28type NULL,
    redeemer_data_id bigint NOT NULL,
    CONSTRAINT redeemer_p_pkey PRIMARY KEY (id)
) PARTITION BY RANGE (id);

---

-- fixed-width partitions -- adjust WIDTH/END_I once MIN/MAX(id) above is
-- known. No cross-table bound-matching requirement here (redeemer isn't
-- join-partitioned against anything) -- redeemer's row count (59.2M) is
-- close to datum's (35.6M), reusing datum_p.sql's width (3,000,000) as a
-- starting point, adjust freely based on redeemer's own id range.

DO $$
DECLARE
    i integer;
    width bigint := 3000000;
    end_i integer := 29; -- ceil(MAX(id) / width) -- SET THIS from the query above
BEGIN
    FOR i IN 0..end_i LOOP
        EXECUTE format(
            'CREATE TABLE redeemer_part_%s
             PARTITION OF redeemer_p
             FOR VALUES FROM (%s) TO (%s)',
            i, i::bigint * width, (i+1)::bigint * width
        );
        -- carry over the same autovacuum tuning redeemer already has
        -- (migration-4-0010) -- storage params on a partitioned parent
        -- do NOT propagate to partitions automatically, must set per-child.
        EXECUTE format(
            'ALTER TABLE redeemer_part_%s SET (
                autovacuum_analyze_scale_factor = 0.01,
                autovacuum_analyze_threshold = 2000,
                autovacuum_vacuum_cost_limit = 2000
            )', i
        );
    END LOOP;
END $$;

CREATE TABLE redeemer_part_default
PARTITION OF redeemer_p DEFAULT;
-- monitor this one: rows here (ids beyond end_i*width, i.e. new chain tip
-- inserts once this table is live) get none of the partition-pruning
-- benefit. Premake more partitions ahead of chain tip before swapping in,
-- same caveat as pg_partman's p_premake in the doc.

ALTER TABLE redeemer_part_default SET (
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
    WHERE inhparent = 'redeemer_p'::regclass
  LOOP
    EXECUTE format('ALTER TABLE %s OWNER TO cardano', r.child);
  END LOOP;
END $$;

---

-- Data copy, batched per partition width -- NOT a single INSERT...SELECT.
-- Same reasoning as the other _p.sql files: no resume point if a giant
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
        INSERT INTO redeemer_p (id, tx_id, unit_mem, unit_steps, fee, purpose, index, script_hash, redeemer_data_id)
        SELECT id, tx_id, unit_mem, unit_steps, fee, purpose, index, script_hash, redeemer_data_id
        FROM redeemer
        WHERE id >= i::bigint*width AND id < (i+1)::bigint*width;
        COMMIT;
    END LOOP;
END $$;

-- catch anything at/after the premade range (chain tip moved on during copy)
-- -- keep the upper bound (30 below) in sync with end_i+1 above before running.
INSERT INTO redeemer_p (id, tx_id, unit_mem, unit_steps, fee, purpose, index, script_hash, redeemer_data_id)
SELECT id, tx_id, unit_mem, unit_steps, fee, purpose, index, script_hash, redeemer_data_id
FROM redeemer
WHERE id >= 30::bigint*3000000; -- keep in sync with end_i above

---

SELECT COUNT(*) FROM redeemer;   -- 59461295
SELECT COUNT(*) FROM redeemer_p; -- 59461295
---

-- swap in. This needs an ACCESS EXCLUSIVE lock and db-sync must be paused
-- (or briefly blocked) around this -- redeemer is hot-write (every Plutus
-- script execution inserts here). Re-run the "catch anything" INSERT
-- above immediately before this block to minimize the gap.

ALTER TABLE IF EXISTS public.redeemer_p
    OWNER to cardano;

BEGIN;

LOCK TABLE redeemer IN ACCESS EXCLUSIVE MODE;

ALTER TABLE redeemer RENAME TO redeemer_old;
ALTER TABLE redeemer_p RENAME TO redeemer;
ALTER SEQUENCE redeemer_id_seq OWNED BY redeemer.id;

COMMIT;

--

REVOKE ALL ON TABLE public.redeemer FROM readonly_users;
GRANT ALL ON TABLE public.redeemer TO cardano;
GRANT SELECT ON TABLE public.redeemer TO readonly_users;

---

-- recreate on the (renamed) partitioned parent -- CREATE INDEX on a
-- partitioned table auto-propagates to every existing + future partition.
-- Neither is redundant with the PK (id alone).

CREATE INDEX IF NOT EXISTS idx_redeemer_tx_id
    ON public.redeemer USING btree (tx_id ASC NULLS LAST) TABLESPACE fastidx;

CREATE INDEX IF NOT EXISTS redeemer_redeemer_data_id_idx
    ON public.redeemer USING btree (redeemer_data_id ASC NULLS LAST) TABLESPACE fastidx;

---

-- VACUUM ANALYZE before judging query performance -- the batched
-- INSERT...SELECT copy-in never sets transaction-visibility hint bits;
-- skipping this makes first reads look far slower than they really are
-- (measured directly on tx_metadata a few turns back: 16.5s of
-- re-fetching/dirtying cold pages vs 220ms for the actual index work).
VACUUM ANALYZE redeemer;

---

-- find views that refer to 'redeemer', will refer to 'redeemer_old' after swap
SELECT DISTINCT dependent_ns.nspname AS schema, dependent_view.relname AS view_name
FROM pg_depend
JOIN pg_rewrite ON pg_depend.objid = pg_rewrite.oid
JOIN pg_class AS dependent_view ON pg_rewrite.ev_class = dependent_view.oid
JOIN pg_class AS source_table ON pg_depend.refobjid = source_table.oid
JOIN pg_namespace dependent_ns ON dependent_ns.oid = dependent_view.relnamespace
WHERE source_table.relname = 'redeemer_old'
  AND dependent_view.relkind = 'v';

---

-- test query planner for partition pruning:

-- no real query site filters redeemer by anything at all -- confirms the
-- own-id choice buys locality only, same honest tradeoff as tx_in.
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.redeemer WHERE id = 25000000;
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.redeemer_old WHERE id = 25000000;

-- confirm tx_id alone (no real query site does this, but this is the
-- only indexed non-PK column) -- expect Append across all partitions,
-- same shape as tx_in's own caveat cases.
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.redeemer WHERE tx_id = 50000000;
